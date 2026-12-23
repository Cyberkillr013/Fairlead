#include "fake_rdp_server.h"

#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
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

// Colour bars above a grey ramp, with a white F in the middle: shows at a glance whether
// colours, orientation and size are right. In blue, green, red, unused.
static uint32_t picture(uint32_t x, uint32_t y, uint32_t width, uint32_t height)
{
	static const uint32_t bars[8] = { 0xFFFFFF, 0xFFFF00, 0x00FFFF, 0x00FF00,
		                              0xFF00FF, 0xFF0000, 0x0000FF, 0x202020 };
	const uint32_t unit = height / 12, left = width / 2 - 2 * unit, top = height / 4;
	const uint32_t fx = (x - left) / (unit ? unit : 1), fy = (y - top) / (unit ? unit : 1);
	if (x >= left && y >= top && fx < 4 && fy < 6 && (fx == 0 || fy == 0 || (fy == 2 && fx < 3)))
		return 0xFFFFFF;
	if (y < height * 3 / 4)
		return bars[x * 8 / width];
	return (x * 255 / width) * 0x010101;
}

// Uncompressed pictures travel with the bottom row first.
static void send_pixels(rdpContext *context, uint32_t left, uint32_t top, uint32_t width,
                        uint32_t height, const uint32_t *pixels)
{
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
	(void)context->update->SurfaceBits(context, &command);
}

static void draw_picture(rdpContext *context)
{
	enum { TILE = 64 };
	const uint32_t width = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
	const uint32_t height = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
	for (uint32_t top = 0; top < height; top += TILE) {
		for (uint32_t left = 0; left < width; left += TILE) {
			uint32_t pixels[TILE * TILE];
			const uint32_t w = MIN(TILE, width - left), h = MIN(TILE, height - top);
			for (uint32_t i = 0; i < w * h; i++)
				pixels[i] = picture(left + i % w, top + h - 1 - i / w, width, height);
			send_pixels(context, left, top, w, h, pixels);
		}
	}
}

static void draw_square(rdpContext *context, uint32_t left, uint32_t top)
{
	enum { SIDE = 32 };
	uint32_t pixels[SIDE * SIDE];
	for (int i = 0; i < SIDE * SIDE; i++)
		pixels[i] = 0xEE2211;
	const uint32_t width = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
	const uint32_t height = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
	if (left + SIDE <= width && top + SIDE <= height)
		send_pixels(context, left, top, SIDE, SIDE, pixels);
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
	if (channel->id != 0)
		(void)peer->SendChannelPacket(peer, channel->id, total, flags, data, len);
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
enum { READY = 1, LIST = 2, LIST_ANSWER = 3, ASK = 4, ANSWER = 5, CAPS = 7, ASK_FILE = 8, FILE_ANSWER = 9 };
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
		for (size_t at = 0; at + 6 <= len;) {
			text = text || read32(body + at) == UNICODE_TEXT;
			at += 4;
			while (at + 2 <= len && (body[at] || body[at + 1]))
				at += 2;
			at += 2;
		}
		S->offered_text = text;
		clipboard_send(peer, LIST_ANSWER, ANSWER_OK, NULL, 0);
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
	case ANSWER:
		S->answer_failed = (flags & ANSWER_OK) == 0;
		S->answer_len = (uint32_t)MIN(len, FAKE_BUFFER);
		memcpy(S->answer, body, S->answer_len);
		if (!S->answer_failed)
			say_text(body, len);
		S->answers++;
		break;
	case FILE_ANSWER:
		S->file_failed = (flags & ANSWER_OK) == 0;
		S->file_answers++;
		break;
	default:
		break;
	}
}

// Dynamic channels (MS-RDPEDYC), just enough for one: display control (MS-RDPEDISP).
enum { DISPLAY_ID = 7 };

static void dynamic_receive(freerdp_peer *peer, const uint8_t *data, size_t len)
{
	static const char name[] = "Microsoft::Windows::RDS::DisplayControl";
	if (len < 2)
		return;
	const int command = data[0] >> 4;
	if (command == 5) { // the client's version: create the channel
		uint8_t create[2 + sizeof(name)] = { 0x10, DISPLAY_ID };
		memcpy(create + 2, name, sizeof(name));
		send_message(peer, &dynamic, create, sizeof(create));
	} else if (command == 1 && data[1] == DISPLAY_ID && len >= 6 && read32(data + 2) == 0) {
		const uint32_t caps[] = { 5, 20, 1, 8192, 8192 };
		uint8_t message[2 + sizeof(caps)] = { 0x30, DISPLAY_ID };
		memcpy(message + 2, caps, sizeof(caps));
		send_message(peer, &dynamic, message, sizeof(message));
	} else if (command == 3 && data[1] == DISPLAY_ID && len >= 2 + 16 + 40 && read32(data + 2) == 2) {
		const uint8_t *monitor = data + 2 + 16; // flags, left, top, width, height, ...
		const uint32_t width = read32(monitor + 12), height = read32(monitor + 16);
		S->asked_width = (int)width;
		S->asked_height = (int)height;
		S->asked_scale = (int)read32(monitor + 32);
		SAY("resize %ux%u at %d%%", width, height, (int)S->asked_scale);
		rdpSettings *s = peer->context->settings;
		if (freerdp_settings_set_uint32(s, FreeRDP_DesktopWidth, width) &&
		    freerdp_settings_set_uint32(s, FreeRDP_DesktopHeight, height))
			(void)peer->context->update->DesktopResize(peer->context);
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

static BOOL on_yes(freerdp_peer *peer)
{
	(void)peer;
	return TRUE;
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
	SAY("desktop %ux%u, %u bits", freerdp_settings_get_uint32(s, FreeRDP_DesktopWidth),
	    freerdp_settings_get_uint32(s, FreeRDP_DesktopHeight), S->color_depth);

	if (clipboard.id == 0 && dynamic.id == 0) { // first time in this connection
		find_channel(s, &clipboard);
		find_channel(s, &dynamic);
		S->clipboard_joined = clipboard.id != 0;
		if (clipboard.id != 0) {
			const uint32_t caps[] = { 1, 1 | 12 << 16, 2, 0x02 | 0x04 | 0x10 }; // claims files
			clipboard_send(peer, CAPS, 0, caps, sizeof(caps));
			clipboard_send(peer, READY, 0, NULL, 0);
			S->clipboard_ready++;
		}
		const uint8_t version[] = { 0x50, 0, 1, 0 };
		send_message(peer, &dynamic, version, sizeof(version));
	}
	S->activated++;
	if (talking)
		draw_picture(peer->context);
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
			draw_square(input->context, x, y);
	}
	return TRUE;
}

static BOOL on_key(rdpInput *input, UINT16 flags, UINT8 code)
{
	(void)input;
	const int full = code | (flags & KBD_FLAGS_EXTENDED);
	if (flags & KBD_FLAGS_RELEASE)
		S->key_released = full;
	else
		S->key = full;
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
		clipboard_send(peer, ASK, 0, &format, 4);
		S->ask_format = 0;
	}
	if (S->ask_file) {
		const uint32_t request[] = { 1, 0, 1, 0, 0, 8 };
		clipboard_send(peer, ASK_FILE, 0, request, sizeof(request));
		S->ask_file = 0;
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
	if (S->draw) {
		S->draw = 0;
		draw_square(peer->context, 40, 60);
	}
	if (S->redirect) {
		S->redirect = 0;
		send_redirect(peer);
	}
	act_on_clipboard_wishes(peer);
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
	peer->PostConnect = on_yes;
	peer->Activate = on_activate;
	peer->ReceiveChannelData = on_channel_data;
	rdpInput *input = peer->context->input;
	input->MouseEvent = on_mouse;
	input->KeyboardEvent = on_key;
	input->UnicodeKeyboardEvent = on_unicode;
	clipboard.id = dynamic.id = 0;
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
