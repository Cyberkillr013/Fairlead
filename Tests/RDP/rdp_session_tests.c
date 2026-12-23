// A real login: the wrapper against the server half of FreeRDP, which Scripts/build-rdp.sh
// builds along with the client. The server runs in a child process and draws one coloured
// square; nothing of this Mac's screen is involved. Only 127.0.0.1 and made-up names.
#include "fairlead_rdp.h"

#include <arpa/inet.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rsa.h>
#include <openssl/sha.h>

#include <freerdp/constants.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/crypto/privatekey.h>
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

#define USER "test-user-7f3a"
#define PASSWORD "fake-password-91c2"

static int failures, checks;
#define CHECK(condition)                                                                    \
	do {                                                                                    \
		checks++;                                                                           \
		if (!(condition)) {                                                                 \
			failures++;                                                                     \
			printf("FAIL line %d: %s\n", __LINE__, #condition);                             \
		}                                                                                   \
	} while (0)

// MARK: Server (child process)

typedef struct {
	atomic_int connections, logins, activated;
	atomic_int mouse_x, mouse_y, wheel, key, key_released, unicode;
	atomic_int draw, redirect; // set by the test
	uint8_t sha256[2][32];
	uint16_t port;
} shared_t;

static shared_t *shared;
static char sam_path[1024];
static char *cert_pem[2], *key_pem[2];

static void make_identity(int index)
{
	EVP_PKEY *key = EVP_RSA_gen(2048);
	X509 *cert = X509_new();
	X509_set_version(cert, X509_VERSION_3);
	ASN1_INTEGER_set(X509_get_serialNumber(cert), 500 + index);
	X509_gmtime_adj(X509_getm_notBefore(cert), -3600);
	X509_gmtime_adj(X509_getm_notAfter(cert), 86400);
	X509_set_pubkey(cert, key);
	X509_NAME *name = X509_get_subject_name(cert);
	X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const uint8_t *)"fake", -1, -1, 0);
	X509_set_issuer_name(cert, name);
	X509_sign(cert, key, EVP_sha256());
	uint8_t *der = NULL;
	const int len = i2d_X509(cert, &der);
	SHA256(der, (size_t)len, shared->sha256[index]);
	OPENSSL_free(der);

	BIO *bio = BIO_new(BIO_s_mem());
	char *text;
	PEM_write_bio_X509(bio, cert);
	long size = BIO_get_mem_data(bio, &text);
	cert_pem[index] = strndup(text, (size_t)size);
	(void)BIO_reset(bio);
	PEM_write_bio_PrivateKey(bio, key, NULL, NULL, 0, NULL, NULL);
	size = BIO_get_mem_data(bio, &text);
	key_pem[index] = strndup(text, (size_t)size);
	BIO_free(bio);
	X509_free(cert);
	EVP_PKEY_free(key);
}

static BOOL on_logon(freerdp_peer *peer, const SEC_WINNT_AUTH_IDENTITY *identity, BOOL automatic)
{
	(void)peer, (void)identity;
	if (automatic)
		shared->logins++;
	return automatic;
}

static BOOL on_yes(freerdp_peer *peer)
{
	(void)peer;
	return TRUE;
}

static BOOL on_activate(freerdp_peer *peer)
{
	(void)peer;
	shared->activated++;
	return TRUE;
}

static BOOL on_mouse(rdpInput *input, UINT16 flags, UINT16 x, UINT16 y)
{
	(void)input;
	if (flags & PTR_FLAGS_WHEEL) {
		const int amount = flags & 0xFF;
		shared->wheel += flags & PTR_FLAGS_WHEEL_NEGATIVE ? amount - 256 : amount;
	} else if (flags & PTR_FLAGS_MOVE) {
		shared->mouse_x = x;
		shared->mouse_y = y;
	}
	return TRUE;
}

static BOOL on_key(rdpInput *input, UINT16 flags, UINT8 code)
{
	(void)input;
	if (flags & KBD_FLAGS_RELEASE)
		shared->key_released = code;
	else
		shared->key = code | (flags & KBD_FLAGS_EXTENDED);
	return TRUE;
}

static BOOL on_unicode(rdpInput *input, UINT16 flags, UINT16 code)
{
	(void)input;
	if (!(flags & KBD_FLAGS_RELEASE))
		shared->unicode = code;
	return TRUE;
}

static void draw_square(rdpContext *context)
{
	enum { SIDE = 32 };
	static uint8_t pixels[SIDE * SIDE * 4];
	for (int i = 0; i < SIDE * SIDE; i++)
		memcpy(&pixels[i * 4], (uint8_t[]){ 0x11, 0x22, 0xEE, 0 }, 4); // B, G, R
	SURFACE_BITS_COMMAND command = { .cmdType = CMDTYPE_SET_SURFACE_BITS,
		                             .destLeft = 40,
		                             .destTop = 60,
		                             .destRight = 40 + SIDE,
		                             .destBottom = 60 + SIDE,
		                             .bmp = { .bpp = 32,
		                                      .width = SIDE,
		                                      .height = SIDE,
		                                      .bitmapDataLength = sizeof(pixels),
		                                      .bitmapData = pixels } };
	(void)context->update->SurfaceBits(context, &command);
}

// What a broker, or an attacker who controls the first server, sends: "go to this other
// computer, here is its certificate, do not ask".
static void send_redirect(freerdp_peer *peer)
{
	const char *addresses[] = { "127.0.0.1" };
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
	    redirection_set_string_option(redirection, LB_TARGET_NET_ADDRESS, addresses[0]) &&
	    redirection_set_byte_option(redirection, LB_TARGET_CERTIFICATE, element,
	                                sizeof(header) + len);
	if (!ok || !peer->SendServerRedirection(peer, redirection))
		_exit(9);
	free(element);
	free(der);
	freerdp_certificate_free(cert);
	redirection_free(redirection);
}

static void serve(int fd, int identity)
{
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
	rdpInput *input = peer->context->input;
	input->MouseEvent = on_mouse;
	input->KeyboardEvent = on_key;
	input->UnicodeKeyboardEvent = on_unicode;
	if (!peer->Initialize(peer))
		_exit(5);
	for (;;) {
		HANDLE handles[32];
		const DWORD count = peer->GetEventHandles(peer, handles, 32);
		if (count == 0 || WaitForMultipleObjects(count, handles, FALSE, 50) == WAIT_FAILED ||
		    !peer->CheckFileDescriptor(peer))
			break;
		if (shared->draw) {
			shared->draw = 0;
			draw_square(peer->context);
		}
		if (shared->redirect) {
			shared->redirect = 0;
			send_redirect(peer);
		}
	}
	peer->Disconnect(peer);
	freerdp_peer_context_free(peer);
	freerdp_peer_free(peer);
}

static void server_main(int listener)
{
	WLog_SetLogLevel(WLog_GetRoot(), WLOG_OFF);
	winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT);
	for (;;) {
		const int fd = accept(listener, NULL, NULL);
		if (fd < 0)
			_exit(6);
		// The connection after a redirect meets the second certificate.
		shared->connections++;
		serve(fd, shared->connections > 1 && shared->activated == 0 ? 1 : 0);
	}
}

// MARK: Client

typedef struct {
	atomic_int decided, connected, closed, frames, resizes, width, height, cursors;
	fairlead_rdp_error error;
	char message[256];
	uint8_t sha256[32], pixel[4];
	fairlead_rdp_frame last;
} client;

static int decide(void *ctx, const char *host, uint16_t port, const uint8_t *der, size_t der_len,
                  uint32_t flags)
{
	(void)host, (void)port, (void)flags;
	client *c = ctx;
	SHA256(der, der_len, c->sha256);
	c->decided++;
	return FAIRLEAD_RDP_CERT_ACCEPT_ONCE;
}

static void state(void *ctx, fairlead_rdp_state state, fairlead_rdp_error error, const char *text)
{
	client *c = ctx;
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
	c->last = *frame;
	memcpy(c->pixel, frame->pixels + frame->dirty_y * frame->stride + frame->dirty_x * 4, 4);
	c->frames++;
}

static void resize(void *ctx, uint32_t width, uint32_t height)
{
	client *c = ctx;
	c->width = (int)width;
	c->height = (int)height;
	c->resizes++;
}

static void cursor(void *ctx, const fairlead_rdp_cursor *cursor)
{
	(void)cursor;
	((client *)ctx)->cursors++;
}

static bool wait_for(atomic_int *value, int wanted)
{
	for (int i = 0; i < 1000 && *value < wanted; i++)
		usleep(10000);
	return *value >= wanted;
}

static fairlead_rdp *start(client *c, const char *password)
{
	const fairlead_rdp_options options = { .host = "127.0.0.1", .port = shared->port,
		                                   .username = USER, .width = 800, .height = 600 };
	const fairlead_rdp_callbacks callbacks = { decide, state, frame, resize, cursor };
	fairlead_rdp *rdp = fairlead_rdp_create(&options, &callbacks, c, NULL);
	CHECK(fairlead_rdp_connect(rdp, password, strlen(password)) == FAIRLEAD_RDP_OK);
	return rdp;
}

// Counts copies of a text in this process's writable memory, also in freed blocks.
static int copies_in_memory(bool wide)
{
	// Assembled here, so that the search does not find itself.
	static const char mixed[] = PASSWORD;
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

static void test_login_and_session(void)
{
	printf("- login with NLA, picture, input\n");
	const int utf8_before = copies_in_memory(false), utf16_before = copies_in_memory(true);
	client c = { 0 };
	fairlead_rdp *rdp = start(&c, PASSWORD);
	CHECK(wait_for(&c.connected, 1));
	CHECK(wait_for(&shared->activated, 1));
	CHECK(c.decided == 1);
	CHECK(memcmp(c.sha256, shared->sha256[0], 32) == 0);
	CHECK(shared->logins == 1);
	CHECK(c.resizes >= 1 && c.width == 800 && c.height == 600);

	shared->draw = 1;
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
	CHECK(wait_for(&shared->unicode, 0x20AC));
	CHECK(shared->mouse_x == 123 && shared->mouse_y == 45);
	CHECK(shared->wheel == 240);
	CHECK(shared->key == 0x14B && shared->key_released == 0x4B);
	fairlead_rdp_request_size(rdp, 1000, 700, 200); // this server has no display control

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
	fairlead_rdp_free(rdp);
	CHECK(c.closed == 1);
	const int utf8_after = copies_in_memory(false) - utf8_before;
	const int utf16_after = copies_in_memory(true) - utf16_before;
	printf("  password copies after closing: %d in UTF-8, %d in UTF-16\n", utf8_after, utf16_after);
	CHECK(utf8_after <= 0 && utf16_after <= 0);
}

static void test_wrong_password(void)
{
	printf("- wrong password\n");
	client c = { 0 };
	fairlead_rdp *rdp = start(&c, "fake-wrong-password");
	CHECK(wait_for(&c.closed, 1));
	CHECK(c.connected == 0);
	printf("  %d: %s\n", c.error, c.message);
	CHECK(c.error == FAIRLEAD_RDP_ERROR_LOGIN || c.error == FAIRLEAD_RDP_ERROR_CONNECTION_LOST);
	fairlead_rdp_free(rdp);
}

static void test_redirect(void)
{
	printf("- a redirect with its own certificate is refused\n");
	shared->activated = 0;
	shared->connections = 0;
	client c = { 0 };
	fairlead_rdp *rdp = start(&c, PASSWORD);
	CHECK(wait_for(&shared->activated, 1));
	CHECK(wait_for(&c.connected, 1));
	shared->activated = 0;
	shared->redirect = 1;
	CHECK(wait_for(&c.closed, 1));
	CHECK(c.error == FAIRLEAD_RDP_ERROR_REDIRECT_REFUSED);
	usleep(300000);
	CHECK(shared->connections == 1); // the other computer was never contacted
	CHECK(c.decided == 1);
	fairlead_rdp_free(rdp);
}

int main(void)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	const char *home = getenv("RDP_TEST_HOME");
	if (!home) {
		printf("Run this through Scripts/test-rdp.sh\n");
		return 2;
	}
	shared = mmap(NULL, sizeof(*shared), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
	make_identity(0);
	make_identity(1);

	// The server's user list: name:domain:LM hash:NT hash
	uint8_t hash[16];
	if (!NTOWFv1A(PASSWORD, strlen(PASSWORD), hash))
		return 2;
	snprintf(sam_path, sizeof(sam_path), "%s/fake-sam", home);
	FILE *sam = fopen(sam_path, "w");
	if (!sam)
		return 2;
	fprintf(sam, "%s:::", USER);
	for (int i = 0; i < 16; i++)
		fprintf(sam, "%02x", hash[i]);
	fprintf(sam, ":::\n");
	fclose(sam);

	const int listener = socket(AF_INET, SOCK_STREAM, 0);
	struct sockaddr_in address = { .sin_family = AF_INET,
		                           .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	socklen_t len = sizeof(address);
	if (bind(listener, (struct sockaddr *)&address, len) != 0 || listen(listener, 4) != 0)
		return 2;
	getsockname(listener, (struct sockaddr *)&address, &len);
	shared->port = ntohs(address.sin_port);
	const pid_t server = fork();
	if (server == 0)
		server_main(listener);
	close(listener);

	test_login_and_session();
	test_wrong_password();
	test_redirect();

	int status = 0;
	CHECK(waitpid(server, &status, WNOHANG) == 0); // the server must have survived
	kill(server, SIGKILL);
	waitpid(server, &status, 0);
	printf("%d checks, %d failed\n", checks, failures);
	return failures ? 1 : 0;
}
