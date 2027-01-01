#include "fake_rdp_server.h"
#include "test_desktop.h"

#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rsa.h>
#include <openssl/sha.h>

#include <freerdp/constants.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/crypto/privatekey.h>
#include <freerdp/error.h>
#include <freerdp/freerdp.h>
#include <freerdp/input.h>
#include <freerdp/peer.h>
#include <freerdp/redirection.h>
#include <freerdp/settings.h>
#include <freerdp/update.h>
#include <winpr/ntlm.h>
#include <winpr/ssl.h>
#include <winpr/synch.h>
#include <winpr/wlog.h>

static fake_server *S;
static bool talking;
static char sam_path[1024];
static char *cert_pem[2], *key_pem[2];

#define SAY(...)                                                                            \
	do {                                                                                    \
		if (talking) {                                                                      \
			printf(__VA_ARGS__);                                                            \
			putchar('\n');                                                                  \
			fflush(stdout);                                                                 \
		}                                                                                   \
	} while (0)

// MARK: Setup

static void make_identity(int index)
{
	EVP_PKEY *key = EVP_RSA_gen(2048);
	X509 *cert = X509_new();
	X509_set_version(cert, X509_VERSION_3);
	ASN1_INTEGER_set(X509_get_serialNumber(cert), 500 + index);
	X509_gmtime_adj(X509_getm_notBefore(cert), -3600);
	X509_gmtime_adj(X509_getm_notAfter(cert), 7 * 86400);
	X509_set_pubkey(cert, key);
	X509_NAME *name = X509_get_subject_name(cert);
	const uint8_t *text = (const uint8_t *)(index ? "fake-server-2" : "fake-server-1");
	X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, text, -1, -1, 0);
	X509_set_issuer_name(cert, name);
	X509_sign(cert, key, EVP_sha256());
	uint8_t *der = NULL;
	const int len = i2d_X509(cert, &der);
	SHA256(der, (size_t)len, S->sha256[index]);
	OPENSSL_free(der);

	BIO *bio = BIO_new(BIO_s_mem());
	char *pem;
	PEM_write_bio_X509(bio, cert);
	long size = BIO_get_mem_data(bio, &pem);
	cert_pem[index] = strndup(pem, (size_t)size);
	(void)BIO_reset(bio);
	PEM_write_bio_PrivateKey(bio, key, NULL, NULL, 0, NULL, NULL);
	size = BIO_get_mem_data(bio, &pem);
	key_pem[index] = strndup(pem, (size_t)size);
	BIO_free(bio);
	X509_free(cert);
	EVP_PKEY_free(key);
}

int fake_server_prepare(fake_server *server, const char *folder)
{
	S = server;
	make_identity(0);
	make_identity(1);

	// The user list: name:domain:LM hash:NT hash
	uint8_t hash[16];
	if (!NTOWFv1A(FAKE_PASSWORD, strlen(FAKE_PASSWORD), hash))
		return -1;
	snprintf(sam_path, sizeof(sam_path), "%s/fake-sam", folder);
	FILE *sam = fopen(sam_path, "w");
	if (!sam)
		return -1;
	fprintf(sam, "%s:::", FAKE_USER);
	for (int i = 0; i < 16; i++)
		fprintf(sam, "%02x", hash[i]);
	fprintf(sam, ":::\n");
	fclose(sam);

	const int listener = socket(AF_INET, SOCK_STREAM, 0);
	struct sockaddr_in address = { .sin_family = AF_INET,
		                           .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	socklen_t len = sizeof(address);
	if (bind(listener, (struct sockaddr *)&address, len) != 0 || listen(listener, 4) != 0)
		return -1;
	getsockname(listener, (struct sockaddr *)&address, &len);
	S->port = ntohs(address.sin_port);
	return listener;
}

// MARK: Picture

enum { TILE = 64 };
static uint32_t desktop_width, desktop_height;
static bool gone;         // sending failed: the client left, and FreeRDP would only pile up more
static bool active;       // false while the session is being reactivated
static bool graphics_on;  // the graphics pipeline is up, with surface 1 as the desktop
static struct {
	bool running;
	uint32_t tile, tiles;
	uint64_t started;
} painting;

static uint64_t now_ms(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000;
}

static void graphics_tile(freerdp_peer *peer, uint32_t left, uint32_t top, uint32_t width,
                          uint32_t height, const uint32_t *pixels);

// Sends a tile given from the top row down. `pixels` may change.
static void send_tile(freerdp_peer *peer, uint32_t left, uint32_t top, uint32_t width,
                      uint32_t height, uint32_t *pixels)
{
	if (graphics_on) {
		graphics_tile(peer, left, top, width, height, pixels);
		return;
	}
	// Here uncompressed pictures travel with the bottom row first.
	for (uint32_t y = 0; y < height / 2; y++) {
		for (uint32_t x = 0; x < width; x++) {
			const uint32_t upper = pixels[y * width + x];
			pixels[y * width + x] = pixels[(height - 1 - y) * width + x];
			pixels[(height - 1 - y) * width + x] = upper;
		}
	}
	SURFACE_BITS_COMMAND command = {
		.cmdType = CMDTYPE_SET_SURFACE_BITS,
		.destLeft = left,
		.destTop = top,
		.destRight = left + width,
		.destBottom = top + height,
		.bmp = { .bpp = 32,
		         .width = (UINT16)width,
		         .height = (UINT16)height,
		         .bitmapDataLength = width * height * 4,
		         .bitmapData = (BYTE *)pixels },
	};
	(void)peer->context->update->SurfaceBits(peer->context, &command);
}

static void start_painting(void)
{
	if (!S->paint)
		return;
	const uint32_t across = (desktop_width + TILE - 1) / TILE;
	const uint32_t down = (desktop_height + TILE - 1) / TILE;
	painting.running = true;
	painting.tile = 0;
	painting.tiles = across * down;
	painting.started = now_ms();
}

// Paints as many tiles as are due by now.
static void go_on_painting(freerdp_peer *peer)
{
	if (!painting.running || !active)
		return;
	const uint64_t passed = now_ms() - painting.started + 1, duration = (uint64_t)S->paint_ms;
	const uint32_t due = passed >= duration ? painting.tiles
	                                        : (uint32_t)(painting.tiles * passed / duration);
	const uint32_t across = (desktop_width + TILE - 1) / TILE;
	// A client that is slow, or gone, must not make the queue grow without end.
	for (; painting.tile < due && !gone && !peer->IsWriteBlocked(peer); painting.tile++) {
		uint32_t pixels[TILE * TILE];
		const uint32_t left = painting.tile % across * TILE, top = painting.tile / across * TILE;
		const uint32_t w = MIN(TILE, desktop_width - left), h = MIN(TILE, desktop_height - top);
		for (uint32_t i = 0; i < w * h; i++)
			pixels[i] = picture(left + i % w, top + i / w, desktop_width, desktop_height);
		send_tile(peer, left, top, w, h, pixels);
	}
	if (painting.tile == painting.tiles) {
		painting.running = false;
		S->paints++;
	}
}

static void draw_square(freerdp_peer *peer, uint32_t left, uint32_t top)
{
	enum { SIDE = 32 };
	uint32_t pixels[SIDE * SIDE];
	for (int i = 0; i < SIDE * SIDE; i++)
		pixels[i] = TEST_DESKTOP_MARK;
	if (left + SIDE <= desktop_width && top + SIDE <= desktop_height)
		send_tile(peer, left, top, SIDE, SIDE, pixels);
}

// MARK: Channels (static ones, spoken by hand so that tests can also send nonsense)

typedef struct {
	const char *name;
	UINT16 id; // 0 = the client did not open it
	uint8_t *data;
	size_t len;
	void (*receive)(freerdp_peer *peer, const uint8_t *data, size_t len);
} channel_t;

static uint32_t read32(const uint8_t *data)
{
	uint32_t value;
	memcpy(&value, data, 4);
	return value;
}

static void send_part(freerdp_peer *peer, const channel_t *channel, const uint8_t *data, size_t len,
                      size_t total, uint32_t flags)
{
	if (channel->id != 0 && !gone && !peer->SendChannelPacket(peer, channel->id, total, flags, data, len))
		gone = true;
}

static void send_message(freerdp_peer *peer, const channel_t *channel, const void *data, size_t len)
{
	const uint8_t *bytes = data;
	for (size_t at = 0; at < len || at == 0; at += CHANNEL_CHUNK_LENGTH) {
		const size_t part = MIN(len - at, CHANNEL_CHUNK_LENGTH);
		send_part(peer, channel, bytes + at, part, len,
		          (at == 0 ? CHANNEL_FLAG_FIRST : 0) | (at + part == len ? CHANNEL_FLAG_LAST : 0));
		if (len == 0)
			break;
	}
}

static void clipboard_receive(freerdp_peer *peer, const uint8_t *data, size_t len);
static void dynamic_receive(freerdp_peer *peer, const uint8_t *data, size_t len);
static channel_t clipboard = { .name = "cliprdr", .receive = clipboard_receive };
static channel_t dynamic = { .name = "drdynvc", .receive = dynamic_receive };

// MS-RDPECLIP message types
enum { READY = 1, LIST = 2, LIST_ANSWER = 3, ASK = 4, ANSWER = 5, CAPS = 7, ASK_FILE = 8, FILE_ANSWER = 9,
       LOCK = 10, UNLOCK = 11 };
enum { ANSWER_OK = 1, ANSWER_FAIL = 2, UNICODE_TEXT = 13 };

static void clipboard_send(freerdp_peer *peer, uint16_t type, uint16_t flags, const void *data,
                           uint32_t len)
{
	uint8_t *message = malloc(8 + (size_t)len);
	memcpy(message, &type, 2);
	memcpy(message + 2, &flags, 2);
	memcpy(message + 4, &len, 4);
	if (len > 0)
		memcpy(message + 8, data, len);
	send_message(peer, &clipboard, message, 8 + (size_t)len);
	free(message);
}

static void say_text(const uint8_t *utf16, size_t len)
{
	char line[256];
	size_t out = 0;
	for (size_t i = 0; i + 1 < len && out < sizeof(line) - 1; i += 2) {
		const unsigned unit = utf16[i] | (unsigned)utf16[i + 1] << 8;
		if (unit == 0)
			break;
		line[out++] = unit >= 32 && unit < 127 ? (char)unit : '?';
	}
	line[out] = 0;
	SAY("clipboard %zu bytes: %s", len, line);
}

#include "fake_file_paste.h"

static void clipboard_receive(freerdp_peer *peer, const uint8_t *data, size_t len)
{
	if (len < 8)
		return;
	const uint16_t type = data[0], flags = data[2];
	const uint8_t *body = data + 8;
	len -= 8;
	switch (type) {
	case LIST: {
		// Entries: id, then a name in UTF-16 with terminator
		bool text = false;
		paste.format = 0;
		for (size_t at = 0; at + 6 <= len;) {
			text = text || read32(body + at) == UNICODE_TEXT;
			const char wanted[] = "F\0i\0l\0e\0G\0r\0o\0u\0p\0D\0e\0s\0c\0r\0i\0p\0t\0o\0r\0W\0\0";
			if (at + 4 + sizeof(wanted) <= len &&
			    memcmp(body + at + 4, wanted, sizeof(wanted)) == 0)
				paste.format = read32(body + at);
			at += 4;
			while (at + 2 <= len && (body[at] || body[at + 1]))
				at += 2;
			at += 2;
		}
		S->offered_text = text;
		S->offered_files = paste.format != 0;
		if (paste.format != 0)
			SAY("files on offer");
		if (!S->hold_lists)
			clipboard_send(peer, LIST_ANSWER, S->refuse_lists ? ANSWER_FAIL : ANSWER_OK, NULL, 0);
		S->offers++;
		if (text && talking)
			S->ask_format = UNICODE_TEXT;
		break;
	}
	case ASK:
		if (len >= 4 && read32(body) == UNICODE_TEXT)
			clipboard_send(peer, ANSWER, ANSWER_OK, S->text, S->text_len);
		else
			clipboard_send(peer, ANSWER, ANSWER_FAIL, NULL, 0);
		S->text_requests++;
		break;
	case CAPS:
		S->client_clip_flags = len >= 16 ? (int)read32(body + 12) : 0;
		break;
	case ANSWER:
		if (paste_got_list(peer, (flags & ANSWER_OK) != 0, body, len))
			break;
		S->answer_failed = (flags & ANSWER_OK) == 0;
		S->answer_len = (uint32_t)MIN(len, FAKE_BUFFER);
		memcpy(S->answer, body, S->answer_len);
		if (!S->answer_failed)
			say_text(body, len);
		S->answers++;
		break;
	case FILE_ANSWER:
		if (paste_got_part(peer, (flags & ANSWER_OK) != 0, body, len))
			break;
		S->file_answer_stream = len >= 4 ? (int)read32(body) : -1;
		S->file_answer_len = len >= 4 ? (int)len - 4 : 0;
		if (len > 4)
			memcpy(S->answer, body + 4, MIN(len - 4, FAKE_BUFFER));
		S->file_failed = (flags & ANSWER_OK) == 0;
		S->file_answers++;
		break;
	default:
		break;
	}
}

// MARK: Dynamic channels (MS-RDPEDYC), just enough for two of them

enum { DISPLAY_ID = 7, GRAPHICS_ID = 8, DYNAMIC_MAX = 1590 };

static void dynamic_send(freerdp_peer *peer, uint8_t id, const void *data, size_t len)
{
	uint8_t message[6 + DYNAMIC_MAX];
	const uint8_t *bytes = data;
	size_t header = 2;
	message[0] = 0x30;
	message[1] = id;
	if (len > DYNAMIC_MAX) { // first part, with the total as 4 bytes
		const uint32_t total = (uint32_t)len;
		message[0] = 0x28;
		memcpy(message + 2, &total, 4);
		header = 6;
	}
	do {
		const size_t part = MIN(len, DYNAMIC_MAX);
		memcpy(message + header, bytes, part);
		send_message(peer, &dynamic, message, header + part);
		bytes += part;
		len -= part;
		message[0] = 0x30;
		header = 2;
	} while (len > 0);
}

static void dynamic_create(freerdp_peer *peer, uint8_t id, const char *name)
{
	uint8_t create[80] = { 0x10, id };
	const size_t len = strlen(name) + 1;
	memcpy(create + 2, name, len);
	send_message(peer, &dynamic, create, 2 + len);
}

// Graphics pipeline (MS-RDPEGFX), uncompressed
enum {
	TILE_TO_SURFACE = 0x01,
	SURFACE_TO_CACHE = 0x06,
	CREATE_SURFACE = 0x09,
	DELETE_SURFACE = 0x0A,
	START_FRAME = 0x0B,
	END_FRAME = 0x0C,
	RESET_GRAPHICS = 0x0E,
	MAP_SURFACE = 0x0F,
	CAPS_ADVERTISE = 0x12,
	CAPS_CONFIRM = 0x13,
};

static void graphics_send(freerdp_peer *peer, uint16_t type, const void *data, size_t len)
{
	uint8_t *message = calloc(1, 10 + len);
	const uint32_t total = (uint32_t)(8 + len);
	message[0] = 0xE0; // one segment
	message[1] = 0x04; // not compressed
	memcpy(message + 2, &type, 2);
	memcpy(message + 6, &total, 4);
	memcpy(message + 10, data, len);
	dynamic_send(peer, GRAPHICS_ID, message, 10 + len);
	free(message);
}

static void create_surface(freerdp_peer *peer, uint16_t id, uint16_t width, uint16_t height)
{
	uint8_t create[7];
	const uint16_t values[] = { id, width, height };
	memcpy(create, values, 6);
	create[6] = 0x20; // no alpha
	graphics_send(peer, CREATE_SURFACE, create, sizeof(create));
}

static void graphics_resize(freerdp_peer *peer, uint32_t width, uint32_t height)
{
	uint8_t reset[332] = { 0 }; // always this long
	const uint32_t size[] = { width, height, 1, 0, 0, width - 1, height - 1, 1 };
	memcpy(reset, size, sizeof(size));
	graphics_send(peer, RESET_GRAPHICS, reset, sizeof(reset));
	const uint16_t surface = 1;
	if (graphics_on)
		graphics_send(peer, DELETE_SURFACE, &surface, 2);
	create_surface(peer, surface, (uint16_t)width, (uint16_t)height);
	const uint32_t map[] = { surface, 0, 0 };
	graphics_send(peer, MAP_SURFACE, map, sizeof(map));
	graphics_on = true;
}

static void graphics_tile(freerdp_peer *peer, uint32_t left, uint32_t top, uint32_t width,
                          uint32_t height, const uint32_t *pixels)
{
	static uint32_t frame;
	const uint32_t start[] = { 0, ++frame };
	const uint32_t len = width * height * 4;
	const uint16_t rect[] = { (uint16_t)left, (uint16_t)top, (uint16_t)(left + width),
		                      (uint16_t)(top + height) };
	uint8_t *tile = calloc(1, 17 + len);
	tile[0] = 1;    // surface; codec 0
	tile[4] = 0x20; // no alpha
	memcpy(tile + 5, rect, 8);
	memcpy(tile + 13, &len, 4);
	memcpy(tile + 17, pixels, len);
	graphics_send(peer, START_FRAME, start, sizeof(start));
	graphics_send(peer, TILE_TO_SURFACE, tile, 17 + len);
	graphics_send(peer, END_FRAME, &frame, 4);
	free(tile);
}

static void attack_graphics(freerdp_peer *peer, int attack)
{
	switch (attack) {
	case FAKE_ATTACK_HUGE_SURFACE:
		create_surface(peer, 2, 65535, 65535);
		break;
	case FAKE_ATTACK_MANY_LARGE_SURFACES:
		for (uint16_t id = 2; id < 40; id++)
			create_surface(peer, id, 4096, 4096);
		break;
	case FAKE_ATTACK_MANY_TINY_SURFACES:
		// 60 x 60 becomes 64 x 64, 16 KB each: a gigabyte in all
		for (uint32_t id = 2; id < 65535; id++)
			create_surface(peer, (uint16_t)id, 60, 60);
		break;
	case FAKE_ATTACK_SAME_SURFACE_AGAIN:
		for (int i = 0; i < 300; i++)
			create_surface(peer, 2, 2000, 2000);
		break;
	case FAKE_ATTACK_FULL_CACHE:
		create_surface(peer, 2, 2000, 2000);
		for (uint16_t slot = 1; slot < 200; slot++) {
			uint8_t store[20] = { 2, 0, (uint8_t)slot }; // surface, key, slot, rectangle
			const uint16_t rest[] = { slot, 0, 0, 2000, 2000 };
			memcpy(store + 10, rest, sizeof(rest));
			graphics_send(peer, SURFACE_TO_CACHE, store, sizeof(store));
		}
		break;
	default:
		break;
	}
}

// Display control (MS-RDPEDISP)
static struct {
	bool waiting;
	uint32_t width, height;
	uint64_t due;
} next_size;

static void set_size(freerdp_peer *peer, uint32_t width, uint32_t height)
{
	desktop_width = width;
	desktop_height = height;
	S->width = (int)width;
	S->height = (int)height;
	if (graphics_on) {
		graphics_resize(peer, width, height);
		start_painting();
		return;
	}
	rdpSettings *s = peer->context->settings;
	active = false; // until on_activate
	if (!freerdp_settings_set_uint32(s, FreeRDP_DesktopWidth, width) ||
	    !freerdp_settings_set_uint32(s, FreeRDP_DesktopHeight, height) ||
	    !peer->context->update->DesktopResize(peer->context))
		_exit(10);
}

static void size_requested(const uint8_t *data, size_t len)
{
	static uint64_t last;
	const uint64_t now = now_ms();
	if (S->size_requests > 0 && now - last < (uint64_t)S->shortest_gap)
		S->shortest_gap = (int)(now - last);
	last = now;
	S->size_requests++;

	// header: type, length; then size of an entry, their number, the entry
	const uint8_t *m = data + 16; // flags, left, top, width, height, mm wide, mm high, ...
	const uint32_t width = read32(m + 12), height = read32(m + 16);
	const uint32_t mm_wide = read32(m + 20), mm_high = read32(m + 24);
	const uint32_t turned = read32(m + 28), scale = read32(m + 32), device = read32(m + 36);
	const bool good = len == 56 && read32(data + 4) == 56 && read32(data + 8) == 40 &&
	                  read32(data + 12) == 1 && read32(m) == 1 && read32(m + 4) == 0 &&
	                  read32(m + 8) == 0 && width % 2 == 0 && width >= 200 && width <= 8192 &&
	                  height >= 200 && height <= 8192 && mm_wide >= 10 && mm_wide <= 10000 &&
	                  mm_high >= 10 && mm_high <= 10000 && turned == 0 && scale >= 100 &&
	                  scale <= 500 && (device == 100 || device == 140 || device == 180);
	SAY("size request %ux%u at %u%%%s", width, height, scale, good ? "" : " INVALID");
	if (!good) {
		S->bad_size_requests++;
		return;
	}
	if (S->ignore_sizes > 0) {
		S->ignore_sizes--;
		return;
	}
	S->asked_width = (int)width;
	S->asked_height = (int)height;
	S->asked_scale = (int)scale;
	if (!next_size.waiting)
		next_size.due = now + (uint64_t)S->resize_delay;
	next_size.waiting = true;
	next_size.width = width;
	next_size.height = height;
}

static void dynamic_receive(freerdp_peer *peer, const uint8_t *data, size_t len)
{
	if (len < 2)
		return;
	const int command = data[0] >> 4;
	const uint8_t id = data[1];
	if (command == 5) { // the client's version: create the channels
		if (!S->no_display_control)
			dynamic_create(peer, DISPLAY_ID, "Microsoft::Windows::RDS::DisplayControl");
		if (S->graphics)
			dynamic_create(peer, GRAPHICS_ID, "Microsoft::Windows::RDS::Graphics");
	} else if (command == 1 && id == DISPLAY_ID && len >= 6 && read32(data + 2) == 0) {
		const uint32_t caps[] = { 5, 20, 1, 8192, 8192 };
		dynamic_send(peer, DISPLAY_ID, caps, sizeof(caps));
	} else if (command == 3 && id == DISPLAY_ID && len >= 2 + 56 && read32(data + 2) == 2) {
		size_requested(data + 2, len - 2);
	} else if (command == 3 && id == GRAPHICS_ID && len >= 10 && data[2] == CAPS_ADVERTISE) {
		// The client offers sets of version, length, flags. Take version 8 with its flags.
		uint32_t confirm[] = { 0x00080004, 4, 0 };
		for (size_t at = 12; at + 12 <= len; at += 8 + read32(data + at + 4))
			if (read32(data + at) == confirm[0])
				confirm[2] = read32(data + at + 8);
		graphics_send(peer, CAPS_CONFIRM, confirm, sizeof(confirm));
		graphics_resize(peer, desktop_width, desktop_height);
		start_painting();
	}
}

static BOOL on_channel_data(freerdp_peer *peer, UINT16 id, const BYTE *data, size_t size,
                            UINT32 flags, size_t total)
{
	(void)total;
	channel_t *channels[] = { &clipboard, &dynamic };
	for (int i = 0; i < 2; i++) {
		channel_t *channel = channels[i];
		if (channel->id != id || id == 0)
			continue;
		if (flags & CHANNEL_FLAG_FIRST)
			channel->len = 0;
		channel->data = realloc(channel->data, channel->len + size + 1);
		memcpy(channel->data + channel->len, data, size);
		channel->len += size;
		if (flags & CHANNEL_FLAG_LAST)
			channel->receive(peer, channel->data, channel->len);
	}
	return TRUE;
}

// FreeRDP numbers the channels in the order the client named them, from 1004.
static void find_channel(const rdpSettings *s, channel_t *channel)
{
	channel->id = 0;
	channel->len = 0;
	const UINT32 count = freerdp_settings_get_uint32(s, FreeRDP_ChannelCount);
	for (UINT32 i = 0; i < count; i++) {
		const CHANNEL_DEF *def = freerdp_settings_get_pointer_array(s, FreeRDP_ChannelDefArray, i);
		if (def && strncmp(def->name, channel->name, 8) == 0)
			channel->id = (UINT16)(1004 + i);
	}
}

// MARK: Connection

static BOOL on_logon(freerdp_peer *peer, const SEC_WINNT_AUTH_IDENTITY *identity, BOOL automatic)
{
	(void)identity;
	if (!automatic)
		return FALSE;
	const char *password = freerdp_settings_get_string(peer->context->settings, FreeRDP_Password);
	S->password_len = password ? (int)strlen(password) : 0;
	S->logins++;
	SAY("login ok, password handed over: %s", S->password_len ? "yes" : "no");
	return TRUE;
}

static BOOL on_connect(freerdp_peer *peer)
{
	(void)peer;
	return TRUE;
}

// Just before the server tells the client the desktop size.
static BOOL on_capabilities(freerdp_peer *peer)
{
	rdpSettings *s = peer->context->settings;
	if (S->first_width == 0)
		return TRUE;
	return freerdp_settings_set_uint32(s, FreeRDP_DesktopWidth, (uint32_t)S->first_width) &&
	       freerdp_settings_set_uint32(s, FreeRDP_DesktopHeight, (uint32_t)S->first_height);
}

static void copy_setting(char *to, size_t size, const rdpSettings *s,
                         FreeRDP_Settings_Keys_String key)
{
	const char *text = freerdp_settings_get_string(s, key);
	snprintf(to, size, "%s", text ? text : "");
}

static BOOL on_activate(freerdp_peer *peer)
{
	const rdpSettings *s = peer->context->settings;
	S->color_depth = freerdp_settings_get_uint32(s, FreeRDP_ColorDepth);
	S->performance_flags = freerdp_settings_get_uint32(s, FreeRDP_PerformanceFlags);
	S->console = freerdp_settings_get_bool(s, FreeRDP_ConsoleSession);
	S->sound_on_server = freerdp_settings_get_bool(s, FreeRDP_RemoteConsoleAudio);
	copy_setting(S->program, sizeof(S->program), s, FreeRDP_AlternateShell);
	copy_setting(S->folder, sizeof(S->folder), s, FreeRDP_ShellWorkingDirectory);
	desktop_width = freerdp_settings_get_uint32(s, FreeRDP_DesktopWidth);
	desktop_height = freerdp_settings_get_uint32(s, FreeRDP_DesktopHeight);
	S->width = (int)desktop_width;
	S->height = (int)desktop_height;
	active = true;
	SAY("desktop %ux%u, %u bits", desktop_width, desktop_height, S->color_depth);

	if (clipboard.id == 0 && dynamic.id == 0) { // first time in this connection
		find_channel(s, &clipboard);
		find_channel(s, &dynamic);
		S->clipboard_joined = clipboard.id != 0;
		if (clipboard.id != 0) {
			if (S->clip_flags == 0)
				S->clip_flags = CLIP_LONG_NAMES | CLIP_STREAMS | CLIP_NO_PATHS | CLIP_LOCKS |
				                CLIP_HUGE;
			const uint32_t caps[] = { 1, 1 | 12 << 16, 2, (uint32_t)S->clip_flags };
			clipboard_send(peer, CAPS, 0, caps, sizeof(caps));
			clipboard_send(peer, READY, 0, NULL, 0);
			S->clipboard_ready++;
		}
		const uint8_t version[] = { 0x50, 0, 1, 0 };
		send_message(peer, &dynamic, version, sizeof(version));
	}
	S->activated++;
	if (!S->graphics) // otherwise the graphics pipeline starts it
		start_painting();
	return TRUE;
}

static BOOL on_mouse(rdpInput *input, UINT16 flags, UINT16 x, UINT16 y)
{
	if (flags & PTR_FLAGS_WHEEL) {
		const int amount = flags & 0xFF;
		const int signed_amount = flags & PTR_FLAGS_WHEEL_NEGATIVE ? amount - 256 : amount;
		S->wheel += signed_amount;
		SAY("wheel %d", signed_amount);
	} else if (flags & PTR_FLAGS_MOVE) {
		S->mouse_x = x;
		S->mouse_y = y;
		SAY("mouse %d,%d", x, y);
	} else {
		SAY("button %s %s at %d,%d",
		    flags & PTR_FLAGS_BUTTON1   ? "left"
		    : flags & PTR_FLAGS_BUTTON2 ? "right"
		    : flags & PTR_FLAGS_BUTTON3 ? "middle"
		                                : "other",
		    flags & PTR_FLAGS_DOWN ? "down" : "up", x, y);
		if (talking && (flags & PTR_FLAGS_DOWN))
			draw_square(input->context->peer, x, y);
	}
	return TRUE;
}

static bool held[512]; // by scancode

static BOOL on_key(rdpInput *input, UINT16 flags, UINT8 code)
{
	const int full = code | (flags & KBD_FLAGS_EXTENDED);
	const bool down = !(flags & KBD_FLAGS_RELEASE);
	if (held[full] != down)
		S->keys_held += down ? 1 : -1;
	held[full] = down;
	if (flags & KBD_FLAGS_RELEASE) {
		S->key_released = full;
		S->keys_up++;
	} else {
		S->key = full;
		S->keys_down++;
		if (full == 0x2F && (held[0x1D] || held[0x11D]) && paste.format != 0)
			paste_start(input->context->peer); // Ctrl+V
	}
	SAY("key %s 0x%03X", flags & KBD_FLAGS_RELEASE ? "up" : "down", full);
	return TRUE;
}

static BOOL on_unicode(rdpInput *input, UINT16 flags, UINT16 code)
{
	(void)input;
	if (!(flags & KBD_FLAGS_RELEASE)) {
		S->unicode = code;
		SAY("text U+%04X", code);
	}
	return TRUE;
}

// What a broker, or an attacker who controls the first server, sends: "go to this other
// computer, here is its certificate, do not ask".
static void send_redirect(freerdp_peer *peer)
{
	rdpRedirection *redirection = redirection_new();
	rdpCertificate *cert = freerdp_certificate_new_from_pem(cert_pem[1]);
	size_t len = 0;
	BYTE *der = freerdp_certificate_get_der(cert, &len);
	// MS-RDPBCGR 2.2.13.1.2: type 32 (certificate), encoding 1 (DER), length, data
	const uint32_t header[] = { 32, 1, (uint32_t)len };
	BYTE *element = malloc(sizeof(header) + len);
	memcpy(element, header, sizeof(header));
	memcpy(element + sizeof(header), der, len);
	const bool ok =
	    redirection_set_flags(redirection, LB_TARGET_NET_ADDRESS | LB_TARGET_CERTIFICATE) &&
	    redirection_set_session_id(redirection, 1) &&
	    redirection_set_string_option(redirection, LB_TARGET_NET_ADDRESS, "127.0.0.1") &&
	    redirection_set_byte_option(redirection, LB_TARGET_CERTIFICATE, element,
	                                sizeof(header) + len);
	if (!ok || !peer->SendServerRedirection(peer, redirection))
		_exit(9);
	free(element);
	free(der);
	freerdp_certificate_free(cert);
	redirection_free(redirection);
}

static void act_on_clipboard_wishes(freerdp_peer *peer)
{
	if (S->offer) {
		const uint8_t text_format[6] = { UNICODE_TEXT };
		clipboard_send(peer, LIST, 0, text_format, sizeof(text_format));
		S->offer = 0;
	}
	if (S->ask_format) {
		const uint32_t format = (uint32_t)S->ask_format;
		for (int i = 0; i < MAX(S->ask_times, 1); i++)
			clipboard_send(peer, ASK, 0, &format, 4);
		S->ask_format = 0;
	}
	if (S->ask_file) {
		const uint32_t request[] = { 1, 0, 1, 0, 0, 8 };
		for (int i = 0; i < S->ask_file; i++) {
			if (S->file_ask_len == 0)
				clipboard_send(peer, ASK_FILE, 0, request, sizeof(request));
			else
				clipboard_send(peer, ASK_FILE, 0, S->file_ask, (uint32_t)S->file_ask_len);
		}
		S->ask_file = 0;
	}
	if (S->paste) {
		S->paste = 0;
		paste_start(peer);
	}
	if (S->send_raw) {
		send_message(peer, &clipboard, S->raw, S->raw_len);
		S->send_raw = 0;
	}
	if (S->send_partial) {
		send_part(peer, &clipboard, S->raw, MIN(S->raw_len, CHANNEL_CHUNK_LENGTH),
		          (size_t)S->send_partial, CHANNEL_FLAG_FIRST);
		S->send_partial = 0;
	}
}

// Returns false when the connection is over.
static bool act_on_wishes(freerdp_peer *peer, int fd)
{
	if (S->draw && active) {
		S->draw = 0;
		draw_square(peer, 40, 60);
	}
	if (S->force_width && active) {
		const int width = S->force_width;
		S->force_width = 0;
		set_size(peer, (uint32_t)width, (uint32_t)S->force_height);
	} else if (S->storm > 0 && active) {
		S->storm--;
		const uint32_t i = (uint32_t)S->storm;
		set_size(peer, 400 + i * 7919 % 1500 / 2 * 2, 300 + i * 104729 % 900);
	} else if (next_size.waiting && active && now_ms() >= next_size.due) {
		next_size.waiting = false;
		if (next_size.width != desktop_width || next_size.height != desktop_height)
			set_size(peer, next_size.width, next_size.height);
	}
	if (S->attack && graphics_on) {
		attack_graphics(peer, S->attack);
		S->attack = 0;
	}
	go_on_painting(peer);
	if (S->redirect) {
		S->redirect = 0;
		send_redirect(peer);
	}
	act_on_clipboard_wishes(peer);
	if (gone)
		return false;
	const int end = S->end;
	if (end == FAKE_END_NONE)
		return true;
	S->end = FAKE_END_NONE;
	if (end == FAKE_END_RESET) {
		const struct linger now = { .l_onoff = 1 };
		setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, sizeof(now));
	} else if (end != FAKE_END_CLOSE) {
		freerdp_set_error_info(peer->context->rdp, end == FAKE_END_LOGOFF
		                                               ? ERRINFO_LOGOFF_BY_USER
		                                               : ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION);
		(void)peer->Close(peer);
		usleep(100000); // let the client read it before the connection closes
	}
	return false;
}

static void serve(int fd)
{
	const int identity = S->certificate ? 1 : 0;
	const int no_signal = 1;
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &no_signal, sizeof(no_signal));
	freerdp_peer *peer = freerdp_peer_new(fd);
	peer->ContextSize = sizeof(rdpContext);
	if (!freerdp_peer_context_new(peer))
		_exit(3);
	rdpSettings *s = peer->context->settings;
	if (!freerdp_settings_set_pointer_len(s, FreeRDP_RdpServerRsaKey,
	                                      freerdp_key_new_from_pem(key_pem[identity]), 1) ||
	    !freerdp_settings_set_pointer_len(s, FreeRDP_RdpServerCertificate,
	                                      freerdp_certificate_new_from_pem(cert_pem[identity]), 1) ||
	    !freerdp_settings_set_string(s, FreeRDP_NtlmSamFile, sam_path) ||
	    !freerdp_settings_set_bool(s, FreeRDP_NlaSecurity, TRUE) ||
	    !freerdp_settings_set_bool(s, FreeRDP_TlsSecurity, FALSE) ||
	    !freerdp_settings_set_bool(s, FreeRDP_RdpSecurity, FALSE) ||
	    !freerdp_settings_set_bool(s, FreeRDP_RestrictedAdminModeSupported,
	                               !S->no_restricted_admin) ||
	    !freerdp_settings_set_bool(s, FreeRDP_SurfaceCommandsEnabled, TRUE) ||
	    // FreeRDP's server would use a channel for these that the client did not open.
	    !freerdp_settings_set_bool(s, FreeRDP_NetworkAutoDetect, FALSE) ||
	    !freerdp_settings_set_bool(s, FreeRDP_SupportHeartbeatPdu, FALSE) ||
	    !freerdp_settings_set_bool(s, FreeRDP_SupportMultitransport, FALSE) ||
	    !freerdp_settings_set_uint32(s, FreeRDP_ColorDepth, 32))
		_exit(4);
	peer->Logon = on_logon;
	peer->PostConnect = on_connect;
	peer->Capabilities = on_capabilities;
	peer->Activate = on_activate;
	peer->ReceiveChannelData = on_channel_data;
	rdpInput *input = peer->context->input;
	input->MouseEvent = on_mouse;
	input->KeyboardEvent = on_key;
	input->UnicodeKeyboardEvent = on_unicode;
	clipboard.id = dynamic.id = 0;
	paste_reset();
	graphics_on = active = gone = false;
	painting.running = next_size.waiting = false;
	memset(held, 0, sizeof(held));
	S->keys_held = 0;
	if (!peer->Initialize(peer))
		_exit(5);

	const int before = S->activated;
	for (;;) {
		HANDLE handles[32];
		const DWORD count = peer->GetEventHandles(peer, handles, 32);
		if (count == 0 || WaitForMultipleObjects(count, handles, FALSE, 10) == WAIT_FAILED ||
		    !peer->CheckFileDescriptor(peer))
			break;
		if (S->activated > before && !act_on_wishes(peer, fd))
			break;
	}
	peer->Disconnect(peer);
	freerdp_peer_context_free(peer);
	freerdp_peer_free(peer);
}

void fake_server_run(fake_server *server, int listener, bool talk)
{
	S = server;
	talking = talk;
	WLog_SetLogLevel(WLog_GetRoot(), WLOG_OFF);
	winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT);
	for (;;) {
		const int fd = accept(listener, NULL, NULL);
		if (fd < 0)
			_exit(6);
		S->connections++;
		SAY("connection %d, certificate %d", (int)S->connections, S->certificate ? 2 : 1);
		serve(fd);
		S->disconnected++;
		SAY("disconnected");
	}
}
