// Changing the desktop size while the window is dragged, what a server may not do with
// sizes, and connecting again quickly. The server is fake_rdp_server.c in a child process.
#include "session_client.h"

#include <errno.h>
#include <mach/mach.h>
#include <signal.h>
#include <sys/wait.h>
#if __has_feature(address_sanitizer)
#include <sanitizer/allocator_interface.h>
#endif

static uint32_t next_random(void)
{
	static uint32_t x = 0x7654321;
	x ^= x << 13;
	x ^= x >> 17;
	x ^= x << 5;
	return x;
}

// Waits until the desktop has this size and nothing more comes.
static bool ends_at(client *c, int width, int height)
{
	for (int i = 0; i < 1600 && (c->width != width || c->height != height); i++)
		usleep(5000);
	usleep(400000);
	return c->width == width && c->height == height && server->width == width &&
	       server->height == height;
}

static bool wait_complete(client *c)
{
	for (int i = 0; i < 1000 && !c->is_complete; i++)
		usleep(5000);
	return c->is_complete;
}

static void server_like(bool graphics, int delay, int paint_ms)
{
	server->graphics = graphics;
	server->resize_delay = delay;
	server->paint = 1;
	server->paint_ms = paint_ms;
	server->no_display_control = server->ignore_sizes = 0;
	server->first_width = server->first_height = 0;
	server->size_requests = server->bad_size_requests = 0;
	server->shortest_gap = 1 << 20;
	server->keys_down = server->keys_up = 0;
}

static const char *kind(bool graphics)
{
	return graphics ? "graphics pipeline" : "deactivate and reactivate";
}

static void test_storm(bool graphics)
{
	printf("- %s: 60 requests a second for 3 seconds\n", kind(graphics));
	server_like(graphics, 40, 120);
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	int keys = 0;
	const double start = seconds();
	for (int i = 0; i < 180; i++) {
		// Grows and shrinks, sometimes jumps, sometimes stays, also beyond the limits
		const int swing = i % 60 < 30 ? i % 60 : 60 - i % 60;
		uint32_t width = 500 + 23u * (uint32_t)swing, height = 400 + 11u * (uint32_t)swing;
		if (i % 17 == 0)
			width = next_random() % 1500;
		if (i % 23 == 0)
			height = next_random() % 1000;
		fairlead_rdp_request_size(rdp, width, height, i % 50 == 0 ? 200 : 100);
		fairlead_rdp_mouse_move(rdp, (uint32_t)i, (uint32_t)i);
		const uint16_t key = (uint16_t)(0x10 + i % 40);
		fairlead_rdp_key(rdp, key, true, false);
		fairlead_rdp_key(rdp, key, false, false);
		keys++;
		usleep(16000);
	}
	const double dragged = seconds() - start;
	fairlead_rdp_request_size(rdp, 901, 555, 100);
	CHECK(ends_at(&c, 900, 555));
	CHECK(!c.closed);
	CHECK(wait_complete(&c));
	CHECK(c.black_when_complete == 0);
	CHECK(server->bad_size_requests == 0);
	printf("  %d requests sent, at least %d ms apart, %d new sizes\n", (int)server->size_requests,
	       (int)server->shortest_gap, (int)c.resizes - 1);
	CHECK(server->size_requests >= 5);
	CHECK(server->size_requests <= dragged * 1000 / FAIRLEAD_RDP_RESIZE_INTERVAL_MS + 2);
	usleep(200000);
	printf("  of %d keys, %d were pressed and %d are still held\n", keys, (int)server->keys_down,
	       (int)server->keys_held);
	CHECK(server->keys_held == 0);
	if (graphics) // never deactivates, so nothing may be lost
		CHECK(server->keys_down == keys && server->keys_up == keys);
	finish(&c, rdp);
}

// A key and a mouse button released at the moment the server deactivates the session. The
// server resizes right after receiving something, so that the release is under way.
static void test_nothing_stays_pressed(void)
{
	printf("- deactivate and reactivate: no key stays pressed\n");
	server_like(false, 0, 0);
	server->paint = 0;
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	for (int i = 0; i < 20; i++) {
		server->force_height = 400 + i;
		server->force_width = 600 + 2 * i;
		for (int j = 0; j < 30; j++) {
			const uint16_t key = (uint16_t)(0x10 + (i + j) % 60);
			fairlead_rdp_key(rdp, key, true, false);
			usleep(200);
			fairlead_rdp_key(rdp, key, false, false);
			usleep(1000);
		}
	}
	CHECK(ends_at(&c, 638, 419));
	CHECK(server->keys_down > 500);
	CHECK(server->keys_held == 0);
	finish(&c, rdp);
}

static void test_early_and_slow(bool graphics)
{
	printf("- %s: asked before the server is ready\n", kind(graphics));
	server_like(graphics, 0, 0);
	client c = { 0 };
	const int before = server->activated;
	fairlead_rdp *rdp = start_with(&c, FAKE_PASSWORD, (fairlead_rdp_options){ 0 });
	CHECK(!fairlead_rdp_can_resize(rdp));
	fairlead_rdp_request_size(rdp, 640, 480, 100);
	fairlead_rdp_request_size(rdp, 700, 500, 150);
	CHECK(wait_for(&server->activated, before + 1));
	CHECK(ends_at(&c, 700, 500));
	CHECK(server->asked_scale == 150 && server->size_requests == 1);
	CHECK(c.resizable == 1 && c.resizable_calls == 1 && fairlead_rdp_can_resize(rdp));

	printf("- %s: the same size, there and back\n", kind(graphics));
	const int resizes = c.resizes;
	fairlead_rdp_request_size(rdp, 700, 500, 150);
	fairlead_rdp_request_size(rdp, 701, 500, 150);
	usleep(400000);
	CHECK(server->size_requests == 1 && c.resizes == resizes);
	fairlead_rdp_request_size(rdp, 800, 600, 150);
	usleep(20000);
	fairlead_rdp_request_size(rdp, 700, 500, 150);
	CHECK(wait_for(&c.resizes, resizes + 2));
	CHECK(ends_at(&c, 700, 500));

	printf("- %s: a slow server, and one that loses requests\n", kind(graphics));
	server->resize_delay = 1100; // longer than until a newer or repeated request
	for (uint32_t i = 0; i < 40; i++) {
		fairlead_rdp_request_size(rdp, 600 + 10 * i, 400 + 5 * i, 100);
		usleep(30000);
	}
	CHECK(ends_at(&c, 990, 595));
	server->resize_delay = 0;
	server->ignore_sizes = 1;
	fairlead_rdp_request_size(rdp, 640, 480, 100);
	CHECK(ends_at(&c, 640, 480));

	printf("- %s: the old size once more is no answer, as when Windows signs in\n", kind(graphics));
	server->ignore_sizes = 1;
	const int lost = server->size_requests;
	fairlead_rdp_request_size(rdp, 720, 520, 100);
	CHECK(wait_for(&server->size_requests, lost + 1));
	server->force_height = 480;
	server->force_width = 640;
	const double asked = seconds();
	while (c.width != 720 && seconds() - asked < 5)
		usleep(2000);
	if (graphics) // sooner than a request that got nothing at all
		CHECK(seconds() - asked < 0.85);
	CHECK(ends_at(&c, 720, 520));

	printf("- %s: a server that never answers is not asked for ever\n", kind(graphics));
	server->ignore_sizes = 1000;
	int requests = server->size_requests;
	fairlead_rdp_request_size(rdp, 860, 640, 100);
	usleep(4500000);
	CHECK(server->size_requests == requests + 3);
	server->ignore_sizes = 0;
	fairlead_rdp_request_size(rdp, 660, 440, 100);
	CHECK(ends_at(&c, 660, 440));
	CHECK(!c.closed);
	finish(&c, rdp);
}

static void test_complete(bool graphics)
{
	printf("- %s: the new picture is announced when it is full\n", kind(graphics));
	server_like(graphics, 0, 500);
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	CHECK(wait_for(&c.frames, 1));
	CHECK(!c.is_complete);
	for (int i = 0; i < 3; i++) {
		CHECK(wait_complete(&c));
		const int width = 700 + i * 130, resizes = c.resizes;
		fairlead_rdp_request_size(rdp, (uint32_t)width, 500, 100);
		CHECK(wait_for(&c.resizes, resizes + 1));
		const int frames = c.frames;
		CHECK(!c.is_complete);
		CHECK(wait_for(&c.frames, frames + 5)); // painting goes on, not complete yet
		CHECK(!c.is_complete);
	}
	CHECK(wait_complete(&c));
	const int complete = c.complete_frames;
	server->draw = 1; // a small change does not make it incomplete again
	CHECK(wait_for(&c.complete_frames, complete + 1));
	CHECK(c.last.dirty_width == 32 && c.last.complete);
	CHECK(c.black_when_complete == 0);

	printf("- %s: a new size in the middle of painting\n", kind(graphics));
	fairlead_rdp_request_size(rdp, 1200, 800, 100);
	usleep(350000);
	fairlead_rdp_request_size(rdp, 500, 400, 100);
	CHECK(ends_at(&c, 500, 400));
	CHECK(wait_complete(&c) && c.black_when_complete == 0);
	finish(&c, rdp);
}

static void test_slow_server(bool graphics)
{
	printf("- %s: pictures still become complete while dragging on a slow server\n",
	       kind(graphics));
	server_like(graphics, 300, 350);
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	CHECK(wait_complete(&c));
	const int before = c.pictures;
	const double start = seconds();
	uint32_t width = 0;
	for (int i = 0; seconds() - start < 4; i++) {
		width = 600 + (uint32_t)(i % 100 < 50 ? i % 100 : 100 - i % 100) * 8;
		fairlead_rdp_request_size(rdp, width, 500, 100);
		usleep(16000);
	}
	const int during = c.pictures - before;
	const double end = seconds();
	while (!(c.width == (int)width && c.is_complete) && seconds() - end < 5)
		usleep(2000);
	const double last = seconds() - end;
	printf("  %d complete pictures in 4 s, the last size complete %.0f ms after the end\n", during,
	       last * 1000);
	CHECK(during >= 5);
	CHECK(last < 1.2);
	CHECK(ends_at(&c, (int)width, 500));
	CHECK(c.black_when_complete == 0);
	finish(&c, rdp);
}

static void test_without_display_control(bool graphics)
{
	printf("- %s: a server without display control\n", kind(graphics));
	server_like(graphics, 0, 0);
	server->no_display_control = 1;
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	fairlead_rdp_request_size(rdp, 1000, 700, 100);
	CHECK(wait_complete(&c));
	usleep(500000);
	CHECK(c.resizable_calls == 0 && !fairlead_rdp_can_resize(rdp));
	CHECK(server->size_requests == 0 && c.width == 800 && c.height == 600);

	printf("- %s: the server changes the size unasked\n", kind(graphics));
	server->force_height = 512;
	server->force_width = 1024;
	CHECK(ends_at(&c, 1024, 512));
	CHECK(wait_complete(&c));
	server->paint = 0; // only sizes
	server->storm = 150;
	CHECK(wait_zero(&server->storm));
	server->paint = 1;
	server->force_height = 480;
	server->force_width = 640;
	CHECK(ends_at(&c, 640, 480));
	CHECK(wait_complete(&c) && !c.closed);
	CHECK(c.black_when_complete == 0);
	finish(&c, rdp);
}

// MARK: Limits

static void refused(const char *what, bool graphics, int width, int height, int attack, bool at_start)
{
	printf("- limits, %s: %s\n", kind(graphics), what);
	server_like(graphics, 0, 0);
	if (at_start) {
		server->first_width = width;
		server->first_height = height;
	}
	client c = { 0 };
	fairlead_rdp *rdp = start_with(&c, FAKE_PASSWORD, (fairlead_rdp_options){ 0 });
	if (!at_start) {
		CHECK(wait_for(&c.connected, 1));
		CHECK(wait_complete(&c));
		if (attack) {
			server->attack = attack;
		} else {
			server->force_height = height;
			server->force_width = width;
		}
	}
	CHECK(wait_for(&c.closed, 1));
	CHECK(c.error == FAIRLEAD_RDP_ERROR_PICTURE_REFUSED);
	CHECK(c.connected == !at_start);
	CHECK(c.width <= FAIRLEAD_RDP_MAX_SIDE && c.height <= FAIRLEAD_RDP_MAX_SIDE);
	CHECK((int64_t)c.width * c.height <= FAIRLEAD_RDP_MAX_PIXELS);
	finish(&c, rdp);
	server->attack = server->force_width = 0;
}

static void test_limits(void)
{
	refused("40000 x 200 at the start", false, 40000, 200, 0, true);
	refused("16000 x 16000 at the start", false, 16000, 16000, 0, true);
	for (int graphics = 0; graphics < 2; graphics++) {
		refused("40000 x 200", graphics, 40000, 200, 0, false);
		refused("200 x 8194", graphics, 200, 8194, 0, false);
		refused("16000 x 16000", graphics, 16000, 16000, 0, false);
		refused("8192 x 4321", graphics, 8192, 4321, 0, false);
	}
	refused("100000 x 100", true, 100000, 100, 0, false);
	refused("a height of 0", true, 640, 0, 0, false);
	refused("a surface of 65535 x 65535", true, 0, 0, FAKE_ATTACK_HUGE_SURFACE, false);
	refused("many large surfaces", true, 0, 0, FAKE_ATTACK_MANY_LARGE_SURFACES, false);
	refused("many tiny surfaces", true, 0, 0, FAKE_ATTACK_MANY_TINY_SURFACES, false);
	refused("a cache without end", true, 0, 0, FAKE_ATTACK_FULL_CACHE, false);

	printf("- limits: the largest desktop still works\n");
	server_like(true, 0, 0);
	server->paint = 0;
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	CHECK(wait_for(&c.resizable, 1));
	fairlead_rdp_request_size(rdp, UINT32_MAX, UINT32_MAX, UINT32_MAX);
	CHECK(ends_at(&c, 8192, 4320));
	CHECK(server->bad_size_requests == 0 && server->asked_scale == 500);
	fairlead_rdp_request_size(rdp, 0, 0, 0);
	CHECK(ends_at(&c, 200, 200));
	CHECK(server->bad_size_requests == 0 && !c.closed);

	printf("- limits: one surface made again and again does not add up\n");
	server->attack = FAKE_ATTACK_SAME_SURFACE_AGAIN;
	CHECK(wait_zero(&server->attack));
	const int frames = c.frames;
	server->draw = 1;
	CHECK(wait_for(&c.frames, frames + 1));
	CHECK(!c.closed);
	finish(&c, rdp);

	const fairlead_rdp_options large = { .host = "127.0.0.1", .username = FAKE_USER,
		                                 .width = 8192, .height = 8192 };
	const fairlead_rdp_callbacks none = { 0 };
	CHECK(fairlead_rdp_create(&large, &none, NULL, NULL) == NULL);
}

// MARK: Connecting again

typedef struct {
	int descriptors, threads;
	size_t bytes;
} usage;

static usage current_usage(void)
{
	usage u = { 0 };
	for (int fd = 0; fd < 1024; fd++)
		u.descriptors += lseek(fd, 0, SEEK_CUR) >= 0 || errno != EBADF;
	thread_act_array_t threads;
	mach_msg_type_number_t count = 0;
	if (task_threads(mach_task_self(), &threads, &count) == KERN_SUCCESS) {
		for (mach_msg_type_number_t i = 0; i < count; i++)
			mach_port_deallocate(mach_task_self(), threads[i]);
		vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(*threads));
	}
	u.threads = (int)count;
#if __has_feature(address_sanitizer)
	u.bytes = __sanitizer_get_current_allocated_bytes();
#endif
	return u;
}

static void lose_and_reconnect(int times)
{
	for (int i = 0; i < times; i++) {
		client c = { 0 };
		fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ .share_clipboard = i % 2 });
		CHECK(wait_for(&c.frames, 1));
		fairlead_rdp_request_size(rdp, 640 + 10 * (uint32_t)i, 480, 100);
		server->end = i % 3 ? FAKE_END_RESET : FAKE_END_CLOSE;
		CHECK(wait_for(&c.closed, 1));
		CHECK(c.error == FAIRLEAD_RDP_ERROR_CONNECTION_LOST);
		const double lost = seconds();
		finish(&c, rdp);
		CHECK(seconds() - lost < 0.1); // so the next one starts within 100 ms
	}
}

static void test_reconnecting(void)
{
	printf("- lost and connected again, 20 times\n");
	server_like(true, 0, 0);
	lose_and_reconnect(5); // FreeRDP sets some things up once and keeps them
	const usage before = current_usage();
	lose_and_reconnect(20);
	const usage after = current_usage();
	printf("  descriptors %d -> %d, threads %d -> %d, memory %zu -> %zu KB\n", before.descriptors,
	       after.descriptors, before.threads, after.threads, before.bytes / 1024,
	       after.bytes / 1024);
	CHECK(after.descriptors == before.descriptors);
	CHECK(after.threads <= before.threads);
	CHECK(after.bytes <= before.bytes + 20 * 1024); // less than 1 KB for each
}

int main(void)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	const char *home = getenv("RDP_TEST_HOME");
	const pid_t child = home ? start_server(home) : -1;
	if (child < 0) {
		printf("Run this through Scripts/test-rdp.sh\n");
		return 2;
	}
	for (int graphics = 0; graphics < 2; graphics++) {
		test_storm(graphics);
		test_early_and_slow(graphics);
		test_complete(graphics);
		test_slow_server(graphics);
		test_without_display_control(graphics);
	}
	test_nothing_stays_pressed();
	test_limits();
	test_reconnecting();

	int status = 0;
	CHECK(waitpid(child, &status, WNOHANG) == 0); // the server must have survived
	kill(child, SIGKILL);
	waitpid(child, &status, 0);
	printf("%d checks, %d failed\n", checks, failures);
	return failures ? 1 : 0;
}
