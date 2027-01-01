#define __STDC_WANT_LIB_EXT1__ 1
#include "fairlead_rdp.h"

#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <wctype.h>
#include <xlocale.h>

#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/sha.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>

#include <freerdp/channels/channels.h>
#include <freerdp/channels/disp.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/client.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/disp.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/codec/region.h>
#include <freerdp/error.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/graphics.h>
#include <freerdp/input.h>
#include <freerdp/settings.h>
#include <freerdp/transport_io.h>
#include <winpr/user.h>
#include <winpr/input.h>
#include <winpr/shell.h>
#include <winpr/synch.h>
#include <winpr/wlog.h>

// Owned by root and always empty: FreeRDP is pointed here instead of ~/.config/freerdp,
// so it can neither read nor write certificates, licences or scripts.
#define NOWHERE "/var/empty/fairlead-rdp"

// Values of FreeRDP_SelectedProtocol, from MS-RDPBCGR 2.2.1.2.1. 0 is RDP without TLS.
#define PROTOCOL_SSL 1u    // TLS only
#define PROTOCOL_HYBRID 2u // TLS, then Network Level Authentication

#define MAX_QUEUED_INPUT 4096
#define MAX_CURSOR_SIZE 384
#define MAX_CLIPBOARD_BYTES ((size_t)FAIRLEAD_RDP_CLIPBOARD_MAX_UNITS * 2)
// Files for the server. More than MAX_FILE_PART in one request is refused rather than answered
// with less, which some programs would take for the end of the file. Requests wait in a queue;
// a server that lets it overflow is disconnected.
#define MAX_FILE_PART (8u * 1024 * 1024)
#define MAX_READ (1024u * 1024) // for one call of read_file, so that a withdrawal is noticed
#define MAX_FILE_REQUESTS 256
#define MAX_DATA_REQUESTS 16
#define MAX_LOCKS 32
#define MAX_FILE_NAME 259 // UTF-16 units; a FILEDESCRIPTORW has room for them and a NUL
// Ids of our two clipboard formats. Any numbers in this range do; the names count.
#define FORMAT_FILE_LIST 0xC0F1u
#define FORMAT_FILE_CONTENTS 0xC0F2u
// Longest message of a channel that is put together in memory; FreeRDP itself would let
// the server go up to 4 GB.
#define MAX_CHANNEL_MESSAGE (16u * 1024 * 1024)
// A size request without an answer: when a newer one may follow, when it is repeated, and
// how often it is sent before giving up. Servers drop requests that come at a bad moment.
#ifndef SIZE_REPEAT_MS // the tests use shorter times
#define SIZE_OVERTAKE_MS 1000
#define SIZE_REPEAT_MS 3000
#endif
#define SIZE_ATTEMPTS 3
// How soon to ask again after the server announced the old size instead.
#define SIZE_AGAIN_MS 500
// While the wanted size keeps changing, the next request waits this long for the last one's
// picture to become complete; otherwise a slow server would never finish one during a drag.
#define SIZE_PICTURE_MS 500
// A wanted size that has not changed for this long is final and need not wait for others.
#define SIZE_SETTLED_MS 100
// What a server may make the graphics pipeline keep, in pixels of 4 bytes: surfaces for three
// of the largest desktops, and a cache a little above the 100 MB of MS-RDPEGFX. Every item
// counts a bit extra, so that very many tiny ones are limited too.
#define MAX_SURFACE_PIXELS (3ull * FAIRLEAD_RDP_MAX_PIXELS)
#define MAX_CACHE_PIXELS (32ull * 1024 * 1024)
#define ITEM_EXTRA_PIXELS 256
// Seconds without any answer until a connection counts as lost.
#define LOST_AFTER 10

typedef struct {
	enum { INPUT_MOUSE, INPUT_MOUSE_EXTENDED, INPUT_KEY, INPUT_UNICODE, INPUT_FOCUS } type;
	uint16_t flags; // INPUT_KEY: bit 0 = down, bit 1 = repeat
	uint16_t a, b;
} input_event;

enum { RELEASES = 32 };
typedef struct {
	input_event event;
	uint16_t what;
	uint64_t at_ms; // 0 = none
} release_t;

typedef struct {
	rdpClientContext common; // must be first
	struct fairlead_rdp *owner;
	pReceiveChannelData receive_channel_data; // FreeRDP's own, see limit_channel_data
	pTCPConnect tcp_connect;                  // FreeRDP's own, see connect_socket
} context_t;

typedef struct {
	rdpPointer base; // must be first
	uint8_t *pixels;
} cursor_t;

// What the server keeps in the graphics pipeline, to limit it. FreeRDP itself does not.
typedef struct {
	pcRdpgfxResetGraphics reset;
	pcRdpgfxCreateSurface create;
	pcRdpgfxDeleteSurface remove;
	pcRdpgfxSurfaceToCache store;
	pcRdpgfxEvictCacheEntry evict;
	uint64_t surface_pixels, cache_pixels;
	uint32_t surfaces[UINT16_MAX + 1], cached[UINT16_MAX + 1]; // pixels by id, 0 = not there
} graphics_t;

typedef struct {
	uint64_t size;
	bool folder;
} file_entry;

typedef struct {
	uint32_t stream, index, flags, length;
	uint32_t offer; // 0 = to be refused
	uint64_t offset;
} file_request;

typedef struct {
	bool ready, good;
	uint32_t stream, offer;
	uint8_t *data;
	size_t len;
} file_answer;

struct fairlead_rdp {
	fairlead_rdp_callbacks callbacks;
	void *ctx;

	char *host, *username, *domain, *folder, *folder_name;
	char *balance, *program, *program_folder, *path;
	fairlead_rdp_options options; // its string pointers point at the copies above
	char *password;
	size_t password_len;

	pthread_t thread; // for joining
	bool free_on_exit; // only touched on the connection's thread

	// Only touched on the connection's thread.
	DispClientContext *disp;
	CliprdrClientContext *clip;
	release_t releases[RELEASES];
	int next_release;
	bool reactivated;
	graphics_t *graphics;
	uint64_t max_area; // the server's own limit in pixels, 0 = unknown
	// The size request under way.
	uint32_t sent_width, sent_height, sent_scale;
	uint64_t sent_at_ms, resized_at_ms, repeat_at_ms;
	int sent_attempts, unanswered;
	bool size_pending;
	// What has been painted since the desktop got its size, until that is everything.
	REGION16 painted;
	bool complete;
	bool picture_refused;
	bool server_closes_channel; // while such a message is being handled
	bool certificate_accepted, certificate_refused, redirect_refused, no_credentials;

	// Everything below is guarded by `lock`.
	pthread_mutex_t lock;
	pthread_cond_t changed;
	pthread_t self; // set by the connection's thread itself; valid when `running`
	bool running;
	bool started, finished, cancelled, timed_out, connected, deciding;
	uint64_t deadline_ns;
	rdpContext *context; // NULL whenever other threads must not touch it
	HANDLE wake;
	input_event *queue;
	size_t queue_len, queue_cap;
	bool can_resize;
	bool size_wanted; // until answered or given up
	uint32_t want_width, want_height, want_scale;
	uint64_t want_since_ms;

	// Clipboard. FreeRDP calls its clipboard functions on a thread of its own; they only
	// touch these fields, and our callback runs on the connection's thread as always.
	bool clip_ready, clip_offer;           // server listens; local text (or none) to announce
	bool clip_asked, clip_ask_again;       // a request to the server is under way
	uint8_t *clip_local;                   // UTF-16, \r\n, with terminator
	size_t clip_local_len;
	uint16_t *clip_remote;                 // waiting for our callback
	size_t clip_remote_units;
	bool clip_remote_seen;                 // clip_remote_hash is what the server sent last
	uint8_t clip_remote_hash[SHA256_DIGEST_LENGTH];
	pcCliprdrClientFormatListResponse clip_accept_list; // FreeRDP's own, see clip_accept_list
	uint32_t clip_flags;                   // what the server's clipboard can do, CB_...
	bool clip_takes_files;
	uint32_t lists_sent, lists_answered;   // format lists; the server answers them in order
	uint32_t data_requests[MAX_DATA_REQUESTS]; // formats the server waits for, oldest first
	size_t data_request_count;

	// The files on offer: none if `file_entries` is NULL.
	file_entry *file_entries;
	size_t file_count;
	uint8_t *file_list; // the message with their names
	size_t file_list_len;
	uint32_t file_offer;      // number of the latest offer, 0 = there never was one
	uint32_t file_list_number; // of the format list that announced it, 0 = not sent yet
	bool files_accepted;
	bool files_answer, files_answer_good; // waiting for files_offered()
	uint32_t files_answer_offer;
	struct {
		bool used;
		uint32_t id, offer;
	} file_locks[MAX_LOCKS];
	size_t next_file_lock;
	// Requests go through a thread of their own, which is the only one to call read_file(),
	// and their answers back to the connection's thread, one at a time.
	file_request file_requests[MAX_FILE_REQUESTS]; // a ring
	size_t file_request_first, file_request_count;
	file_answer file_answer;
	pthread_cond_t files_changed;
	pthread_t file_thread;
	bool file_thread_runs, files_stopped;
};

// MARK: Helpers

static uint64_t now_ns(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static fairlead_rdp *owner_of(rdpContext *context)
{
	return ((context_t *)context)->owner;
}

static void wipe_free(char **text, size_t len)
{
	if (*text)
		memset_s(*text, len, 0, len);
	free(*text);
	*text = NULL;
}

static void wipe_free_bytes(void *bytes, size_t len)
{
	if (bytes)
		memset_s(bytes, len, 0, len);
	free(bytes);
}

static bool is_cancelled(fairlead_rdp *rdp)
{
	pthread_mutex_lock(&rdp->lock);
	const bool cancelled = rdp->cancelled || rdp->timed_out;
	pthread_mutex_unlock(&rdp->lock);
	return cancelled;
}

static bool is_connected(fairlead_rdp *rdp)
{
	pthread_mutex_lock(&rdp->lock);
	const bool connected = rdp->connected;
	pthread_mutex_unlock(&rdp->lock);
	return connected;
}

static void report(fairlead_rdp *rdp, fairlead_rdp_state state, fairlead_rdp_error error,
                   const char *message)
{
	if (rdp->callbacks.state)
		rdp->callbacks.state(rdp->ctx, state, error, message ? message : "");
}

const char *fairlead_rdp_error_text(fairlead_rdp_error error)
{
	switch (error) {
	case FAIRLEAD_RDP_OK:
		return "";
	case FAIRLEAD_RDP_ERROR_INVALID_ARGUMENT:
		return "The connection settings are not valid.";
	case FAIRLEAD_RDP_ERROR_INTERNAL:
		return "The connection could not be started.";
	case FAIRLEAD_RDP_ERROR_CANCELLED:
		return "Disconnected.";
	case FAIRLEAD_RDP_ERROR_HOST_NOT_FOUND:
		return "No computer with this name was found.";
	case FAIRLEAD_RDP_ERROR_UNREACHABLE:
		return "The computer could not be reached. It may be off, or not allow remote desktop "
		       "connections.";
	case FAIRLEAD_RDP_ERROR_TIMEOUT:
		return "The computer did not answer in time.";
	case FAIRLEAD_RDP_ERROR_SECURITY_REFUSED:
		return "The computer does not offer the security that this connection requires.";
	case FAIRLEAD_RDP_ERROR_TLS:
		return "An encrypted connection could not be set up. The computer may only support "
		       "outdated encryption.";
	case FAIRLEAD_RDP_ERROR_CERTIFICATE_REFUSED:
		return "The computer's certificate was not accepted.";
	case FAIRLEAD_RDP_ERROR_LOGIN:
		return "Signing in failed. Check the user name and password.";
	case FAIRLEAD_RDP_ERROR_REDIRECT_REFUSED:
		return "The server tried to send this connection to another computer, which is not "
		       "supported.";
	case FAIRLEAD_RDP_ERROR_CONNECTION_LOST:
		return "The connection was lost.";
	case FAIRLEAD_RDP_ERROR_ENDED_BY_SERVER:
		return "The computer ended the session.";
	case FAIRLEAD_RDP_ERROR_PICTURE_REFUSED:
		return "The computer sent a picture that is too large or not valid, so the connection was "
		       "ended.";
	}
	return "Unknown error.";
}

// MARK: Certificates

static bool name_matches(X509 *cert, const char *host)
{
	ASN1_OCTET_STRING *address = a2i_IPADDRESS(host);
	if (address) {
		ASN1_OCTET_STRING_free(address);
		return X509_check_ip_asc(cert, host, 0) == 1;
	}
	return X509_check_host(cert, host, 0, 0, NULL) == 1;
}

static uint32_t certificate_flags(X509 *cert, const char *host)
{
	uint32_t flags = 0;
	if (!name_matches(cert, host))
		flags |= FAIRLEAD_RDP_CERT_FLAG_HOST_MISMATCH;
	// X509_cmp_current_time: -1 = in the past, 1 = in the future, 0 = unreadable date
	if (X509_cmp_current_time(X509_get0_notAfter(cert)) != 1)
		flags |= FAIRLEAD_RDP_CERT_FLAG_EXPIRED;
	if (X509_cmp_current_time(X509_get0_notBefore(cert)) != -1)
		flags |= FAIRLEAD_RDP_CERT_FLAG_NOT_YET_VALID;
	if (X509_self_signed(cert, 0) == 1)
		flags |= FAIRLEAD_RDP_CERT_FLAG_SELF_SIGNED;
	ERR_clear_error();
	return flags;
}

static bool protocol_allowed(const fairlead_rdp *rdp, const rdpSettings *settings)
{
	const UINT32 protocol = freerdp_settings_get_uint32(settings, FreeRDP_SelectedProtocol);
	return protocol == PROTOCOL_HYBRID || (protocol == PROTOCOL_SSL && rdp->options.allow_no_nla);
}

static bool ask_about_certificate(fairlead_rdp *rdp, const BYTE *pem, size_t pem_len,
                                  const char *host, UINT16 port)
{
	if (!rdp->callbacks.decide || !host || !pem || pem_len == 0 || pem_len > INT_MAX)
		return false;

	// The server's own certificate comes first, followed by the rest of its chain.
	BIO *bio = BIO_new_mem_buf(pem, (int)pem_len);
	X509 *cert = bio ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
	BIO_free(bio);
	unsigned char *der = NULL;
	const int der_len = cert ? i2d_X509(cert, &der) : 0;

	int answer = FAIRLEAD_RDP_CERT_REFUSE;
	if (der && der_len > 0) {
		const uint32_t flags = certificate_flags(cert, host);
		const uint64_t asked = now_ns();
		pthread_mutex_lock(&rdp->lock);
		rdp->deciding = true;
		pthread_mutex_unlock(&rdp->lock);

		answer = rdp->callbacks.decide(rdp->ctx, host, port, der, (size_t)der_len, flags);

		pthread_mutex_lock(&rdp->lock);
		rdp->deciding = false;
		rdp->deadline_ns += now_ns() - asked;
		pthread_mutex_unlock(&rdp->lock);
	}
	OPENSSL_free(der);
	X509_free(cert);
	ERR_clear_error();
	return answer == FAIRLEAD_RDP_CERT_ACCEPT_ONCE;
}

// FreeRDP does not see the user name or password before the certificate is accepted. This
// also keeps the user name out of the first, unencrypted packet, where FreeRDP would
// otherwise put it as a cookie.
static bool hand_over_credentials(fairlead_rdp *rdp, rdpSettings *settings)
{
	if (!rdp->password)
		return true; // already done
	const bool ok = freerdp_settings_set_string(settings, FreeRDP_Username, rdp->username) &&
	                freerdp_settings_set_string(settings, FreeRDP_Domain, rdp->domain) &&
	                freerdp_settings_set_string_len(settings, FreeRDP_Password, rdp->password,
	                                                rdp->password_len);
	wipe_free(&rdp->password, rdp->password_len);
	return ok;
}

// With ExternalCertificateManagement on, FreeRDP asks here about every certificate, also
// ones it would consider valid, and uses neither its certificate store nor its
// "ignore"/"tofu" shortcuts. (libfreerdp/crypto/tls.c, tls_verify_certificate)
static int verify_x509(freerdp *instance, const BYTE *pem, size_t pem_len, const char *host,
                       UINT16 port, DWORD freerdp_flags)
{
	fairlead_rdp *rdp = owner_of(instance->context);
	rdpSettings *settings = instance->context->settings;

	(void)host, (void)port; // the same as ours, but ours is certain
	// Gateways, web requests and redirected connections are never used.
	const DWORD unexpected = VERIFY_CERT_FLAG_GATEWAY | VERIFY_CERT_FLAG_HTTP |
	                         VERIFY_CERT_FLAG_REDIRECT;
	const bool accepted = !(freerdp_flags & unexpected) && protocol_allowed(rdp, settings) &&
	                      ask_about_certificate(rdp, pem, pem_len, rdp->options.host,
	                                            rdp->options.port);
	if (is_cancelled(rdp))
		return -1;
	if (!accepted) {
		rdp->certificate_refused = true;
		return -1;
	}
	// FreeRDP would try to log in with an empty password; nobody wants that by accident.
	if (freerdp_settings_get_uint32(settings, FreeRDP_SelectedProtocol) == PROTOCOL_HYBRID &&
	    rdp->password && (rdp->username[0] == 0 || rdp->password[0] == 0)) {
		rdp->no_credentials = true;
		return -1;
	}
	if (!hand_over_credentials(rdp, settings))
		return -1;
	rdp->certificate_accepted = true;
	report(rdp, FAIRLEAD_RDP_STATE_AUTHENTICATING, FAIRLEAD_RDP_OK, "");
	return 2; // 2 = this session only; 1 would mean "and store it"
}

// The older callbacks are not used with ExternalCertificateManagement. FreeRDP's client
// library installs versions that ask on the terminal, so replace them by a refusal.
static DWORD refuse_certificate(freerdp *instance, const char *host, UINT16 port,
                                const char *common_name, const char *subject, const char *issuer,
                                const char *fingerprint, DWORD flags)
{
	(void)host, (void)port, (void)common_name, (void)subject, (void)issuer, (void)fingerprint;
	(void)flags;
	owner_of(instance->context)->certificate_refused = true;
	return 0;
}

static DWORD refuse_changed_certificate(freerdp *instance, const char *host, UINT16 port,
                                        const char *common_name, const char *subject,
                                        const char *issuer, const char *fingerprint,
                                        const char *old_subject, const char *old_issuer,
                                        const char *old_fingerprint, DWORD flags)
{
	(void)old_subject, (void)old_issuer, (void)old_fingerprint;
	return refuse_certificate(instance, host, port, common_name, subject, issuer, fingerprint,
	                          flags);
}

// FreeRDP asks here when it has no user name or password.
static BOOL authenticate(freerdp *instance, char **username, char **password, char **domain,
                         rdp_auth_reason reason)
{
	(void)username, (void)password, (void)domain;
	// Without NLA it asks before the certificate is known. Continue without; the
	// credentials follow when the certificate has been accepted.
	if (reason == AUTH_TLS)
		return TRUE;
	owner_of(instance->context)->no_credentials = true;
	return FALSE;
}

// A redirecting server can name the next computer's certificate, and FreeRDP then accepts
// that one without asking (rdp_set_target_certificate). Refuse before anything connects.
static BOOL refuse_redirect(freerdp *instance)
{
	owner_of(instance->context)->redirect_refused = true;
	return FALSE;
}

// MARK: Settings

static bool apply_settings(fairlead_rdp *rdp, rdpSettings *s)
{
	const fairlead_rdp_options *o = &rdp->options;
	const struct {
		FreeRDP_Settings_Keys_Bool key;
		BOOL value;
	} flags[] = {
		// Certificates: only our callback decides.
		{ FreeRDP_ExternalCertificateManagement, TRUE },
		{ FreeRDP_IgnoreCertificate, FALSE },
		{ FreeRDP_AutoAcceptCertificate, FALSE },
		{ FreeRDP_AutoDenyCertificate, FALSE },

		// Security layer. RdpSecurity is the old one without TLS: never.
		{ FreeRDP_NegotiateSecurityLayer, TRUE },
		{ FreeRDP_NlaSecurity, TRUE },
		{ FreeRDP_TlsSecurity, o->allow_no_nla },
		{ FreeRDP_RdpSecurity, FALSE },
		{ FreeRDP_UseRdpSecurityLayer, FALSE },
		{ FreeRDP_ExtSecurity, FALSE },
		{ FreeRDP_RdstlsSecurity, FALSE },
		{ FreeRDP_AadSecurity, FALSE },
		{ FreeRDP_Authentication, TRUE }, // FALSE would skip NLA after TLS
		{ FreeRDP_RestrictedAdminModeRequired, o->restricted_admin },
		// Needs Kerberos, which is not compiled in. Never fall back to it silently.
		{ FreeRDP_RemoteCredentialGuard, FALSE },
		{ FreeRDP_SmartcardLogon, FALSE },

		// One direct connection to one computer.
		{ FreeRDP_GatewayEnabled, FALSE },
		{ FreeRDP_AutoReconnectionEnabled, FALSE },
		{ FreeRDP_SupportMultitransport, FALSE },
		{ FreeRDP_SupportMultitransportUdp, FALSE },
		{ FreeRDP_RemoteAssistanceMode, FALSE },
		{ FreeRDP_ConnectChildSession, FALSE },
		{ FreeRDP_VmConnectMode, FALSE },

		// Nothing on disk.
		{ FreeRDP_OldLicenseBehaviour, TRUE }, // TRUE = do not store licences
		{ FreeRDP_BitmapCachePersistEnabled, FALSE },
		{ FreeRDP_TransportDump, FALSE },
		{ FreeRDP_DumpRemoteFx, FALSE },
		{ FreeRDP_UseCommonStdioCallbacks, FALSE },
		{ FreeRDP_CredentialsFromStdin, FALSE },

		// Sharing. NetworkAutoDetect and heartbeats would switch DeviceRedirection on.
		{ FreeRDP_RedirectClipboard, o->share_clipboard },
		{ FreeRDP_RedirectDrives, FALSE },
		{ FreeRDP_RedirectHomeDrive, FALSE },
		{ FreeRDP_RedirectPrinters, o->share_printers },
		{ FreeRDP_RedirectSmartCards, o->share_smartcards },
		{ FreeRDP_RedirectSerialPorts, FALSE },
		{ FreeRDP_RedirectParallelPorts, FALSE },
		{ FreeRDP_RedirectWebAuthN, FALSE },
		{ FreeRDP_DeviceRedirection, o->share_folder || o->share_printers || o->share_smartcards },
		{ FreeRDP_AudioPlayback, o->play_audio },
		{ FreeRDP_AudioCapture, o->share_microphone },
		{ FreeRDP_RemoteConsoleAudio, o->play_audio_on_server },
		{ FreeRDP_NetworkAutoDetect, FALSE },
		{ FreeRDP_SupportHeartbeatPdu, FALSE },

		// Picture. "Synchronous" keeps all channel work on the connection's thread.
		{ FreeRDP_SynchronousStaticChannels, TRUE },
		{ FreeRDP_SynchronousDynamicChannels, TRUE },
		{ FreeRDP_SoftwareGdi, TRUE },
		{ FreeRDP_SupportDynamicChannels, TRUE },
		// The graphics pipeline always uses 32 bits.
		{ FreeRDP_SupportGraphicsPipeline, o->color_depth == 32 },
		{ FreeRDP_GfxH264, TRUE },
		{ FreeRDP_GfxAVC444, TRUE },
		{ FreeRDP_GfxAVC444v2, TRUE },
		{ FreeRDP_SupportDisplayControl, TRUE },
		{ FreeRDP_DynamicResolutionUpdate, TRUE },
		{ FreeRDP_DisableWallpaper, o->disable_wallpaper },
		{ FreeRDP_DisableThemes, o->disable_themes },
		{ FreeRDP_AllowFontSmoothing, !o->disable_font_smoothing },
		{ FreeRDP_AllowDesktopComposition, o->enable_desktop_composition },
		{ FreeRDP_DisableFullWindowDrag, !o->enable_full_window_drag },
		{ FreeRDP_DisableMenuAnims, !o->enable_menu_animations },
		{ FreeRDP_BitmapCacheEnabled, !o->disable_bitmap_cache },

		{ FreeRDP_ConsoleSession, o->admin_session },

		// A quiet connection is probed, so that a dead network is noticed.
		{ FreeRDP_TcpKeepAlive, TRUE },
	};
	for (size_t i = 0; i < sizeof(flags) / sizeof(flags[0]); i++)
		if (!freerdp_settings_set_bool(s, flags[i].key, flags[i].value) ||
		    freerdp_settings_get_bool(s, flags[i].key) != flags[i].value)
			return false;

	// Paths and helpers FreeRDP would otherwise take from the home folder. ActionScript is
	// a script it would run; the default is ~/.config/freerdp/action.sh.
	const struct {
		FreeRDP_Settings_Keys_String key;
		const char *value;
	} strings[] = {
		{ FreeRDP_ServerHostname, o->host },
		{ FreeRDP_HomePath, NOWHERE },
		{ FreeRDP_ConfigPath, NOWHERE },
		{ FreeRDP_LicenseStorePath, NOWHERE },
		{ FreeRDP_ActionScript, NULL },
		{ FreeRDP_CertificateAcceptedFingerprints, NULL },
		{ FreeRDP_CertificateName, NULL },
		{ FreeRDP_UserSpecifiedServerName, NULL },
		{ FreeRDP_AcceptedCert, NULL },
		{ FreeRDP_RedirectionAcceptedCert, NULL },
		{ FreeRDP_TlsSecretsFile, NULL },
		{ FreeRDP_KeyboardPipeName, NULL },
		{ FreeRDP_SspiModule, NULL },
		{ FreeRDP_WinSCardModule, NULL },
		{ FreeRDP_AlternateShell, o->start_program },
		{ FreeRDP_ShellWorkingDirectory, o->start_folder },
		{ FreeRDP_PasswordHash, NULL },
		{ FreeRDP_Username, NULL }, // see hand_over_credentials
		{ FreeRDP_Domain, NULL },
		{ FreeRDP_Password, NULL },
	};
	for (size_t i = 0; i < sizeof(strings) / sizeof(strings[0]); i++)
		if (!freerdp_settings_set_string(s, strings[i].key, strings[i].value))
			return false;

	const uint32_t scale = o->scale_percent;
	const struct {
		FreeRDP_Settings_Keys_UInt32 key;
		UINT32 value;
	} numbers[] = {
		{ FreeRDP_ServerPort, o->port },
		{ FreeRDP_ProxyType, PROXY_TYPE_IGNORE },
		// OpenSSL level 2 refuses keys and ciphers weaker than 112 bits. TLS 1.0 and 1.1
		// sign with SHA-1, which only level 0 permits.
		{ FreeRDP_TlsSecLevel, o->allow_tls10 ? 0 : 2 },
		{ FreeRDP_AuthenticationLevel, 2 }, // 0 would skip certificate checks
		{ FreeRDP_TcpConnectTimeout, o->connect_timeout_ms },
		{ FreeRDP_TcpAckTimeout, o->connect_timeout_ms },
		{ FreeRDP_DesktopWidth, o->width },
		{ FreeRDP_DesktopHeight, o->height },
		{ FreeRDP_DesktopScaleFactor, scale },
		{ FreeRDP_DeviceScaleFactor, scale >= 180 ? 180 : scale >= 140 ? 140 : 100 },
		{ FreeRDP_ColorDepth, o->color_depth },
		{ FreeRDP_ConnectionType, o->network_type },
		// Never files from the server: FreeRDP removes them from what the server offers.
		{ FreeRDP_ClipboardFeatureMask,
		  CLIPRDR_FLAG_LOCAL_TO_REMOTE | CLIPRDR_FLAG_REMOTE_TO_LOCAL |
		      (rdp->callbacks.read_file ? CLIPRDR_FLAG_LOCAL_TO_REMOTE_FILES : 0) },
		// First probe after half the time, then three more in the other half.
		{ FreeRDP_TcpKeepAliveDelay, LOST_AFTER / 2 },
		{ FreeRDP_TcpKeepAliveInterval, 2 },
		{ FreeRDP_TcpKeepAliveRetries, 3 },
		{ FreeRDP_KeyboardLayout, o->keyboard_layout },
	};
	for (size_t i = 0; i < sizeof(numbers) / sizeof(numbers[0]); i++)
		if (!freerdp_settings_set_uint32(s, numbers[i].key, numbers[i].value))
			return false;

	const UINT16 oldest_tls = o->require_tls13 ? TLS1_3_VERSION
	                          : o->allow_tls10 ? TLS1_VERSION
	                                           : TLS1_2_VERSION;
	if (!freerdp_settings_set_uint16(s, FreeRDP_TLSMinVersion, oldest_tls) ||
	    !freerdp_settings_set_uint16(s, FreeRDP_TLSMaxVersion, 0)) // 0 = newest
		return false;

	if (o->share_folder) {
		const char *const drive[] = { "drive", o->share_folder_name, o->share_folder };
		if (!freerdp_client_add_device_channel(s, 3, drive))
			return false;
	}
	if (o->play_audio && o->audio_quality != 0) {
		const char *const sound[] = { "rdpsnd",
			                          o->audio_quality == 1 ? "quality:medium" : "quality:dynamic" };
		if (!freerdp_client_add_static_channel(s, 2, sound) ||
		    !freerdp_client_add_dynamic_channel(s, 2, sound))
			return false;
	}
	if (o->load_balance_info &&
	    !freerdp_settings_set_pointer_len(s, FreeRDP_LoadBalanceInfo, o->load_balance_info,
	                                      strlen(o->load_balance_info)))
		return false;
	return true;
}

// MARK: Picture and cursor

static bool desktop_fits(uint64_t width, uint64_t height)
{
	return width > 0 && height > 0 && width <= FAIRLEAD_RDP_MAX_SIDE &&
	       height <= FAIRLEAD_RDP_MAX_SIDE && width * height <= FAIRLEAD_RDP_MAX_PIXELS;
}

// Ends the connection. Nothing of the refused size may have been allocated before.
static void refuse_picture(rdpContext *context)
{
	owner_of(context)->picture_refused = true;
	freerdp_abort_connect_context(context);
}

static BOOL begin_paint(rdpContext *context)
{
	HGDI_WND hwnd = context->gdi->primary->hdc->hwnd;
	hwnd->invalid->null = TRUE;
	hwnd->ninvalid = 0;
	return TRUE;
}

static void start_picture(fairlead_rdp *rdp)
{
	region16_clear(&rdp->painted);
	rdp->complete = false;
}

// Adds what was just painted. `hwnd->invalid` is only the box around all of it, so the
// single parts count.
static void note_painted(fairlead_rdp *rdp, const rdpGdi *gdi)
{
	if (rdp->complete)
		return;
	const HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	const int width = gdi->width, height = gdi->height; // at most MAX_SIDE
	for (int i = 0; i < hwnd->ninvalid; i++) {
		const GDI_RGN *part = &hwnd->cinvalid[i];
		const RECTANGLE_16 rect = {
			.left = (UINT16)MAX(MIN(part->x, width), 0),
			.top = (UINT16)MAX(MIN(part->y, height), 0),
			.right = (UINT16)MAX(MIN((int64_t)part->x + part->w, width), 0),
			.bottom = (UINT16)MAX(MIN((int64_t)part->y + part->h, height), 0),
		};
		if (rect.left < rect.right && rect.top < rect.bottom &&
		    !region16_union_rect(&rdp->painted, &rdp->painted, &rect))
			return;
	}
	// The region's rectangles never overlap.
	UINT32 count = 0;
	const RECTANGLE_16 *rects = region16_rects(&rdp->painted, &count);
	uint64_t area = 0;
	for (UINT32 i = 0; i < count; i++)
		area += (uint64_t)(rects[i].right - rects[i].left) * (rects[i].bottom - rects[i].top);
	if (area == (uint64_t)width * (uint64_t)height) {
		rdp->complete = true;
		region16_clear(&rdp->painted);
	}
}

static BOOL end_paint(rdpContext *context)
{
	fairlead_rdp *rdp = owner_of(context);
	const rdpGdi *gdi = context->gdi;
	const HGDI_RGN dirty = gdi->primary->hdc->hwnd->invalid;
	if (rdp->picture_refused)
		return TRUE;
	note_painted(rdp, gdi);
	if (dirty->null || !rdp->callbacks.frame || gdi->width <= 0 || gdi->height <= 0)
		return TRUE;

	const int64_t left = MAX(dirty->x, 0), top = MAX(dirty->y, 0);
	const int64_t right = MIN((int64_t)dirty->x + dirty->w, gdi->width);
	const int64_t bottom = MIN((int64_t)dirty->y + dirty->h, gdi->height);
	if (right <= left || bottom <= top)
		return TRUE;
	const fairlead_rdp_frame frame = {
		.pixels = gdi->primary_buffer,
		.width = (uint32_t)gdi->width,
		.height = (uint32_t)gdi->height,
		.stride = gdi->stride,
		.dirty_x = (uint32_t)left,
		.dirty_y = (uint32_t)top,
		.dirty_width = (uint32_t)(right - left),
		.dirty_height = (uint32_t)(bottom - top),
		.complete = rdp->complete,
	};
	rdp->callbacks.frame(rdp->ctx, &frame);
	return TRUE;
}

static void report_size(fairlead_rdp *rdp, const rdpGdi *gdi)
{
	if (rdp->callbacks.resize)
		rdp->callbacks.resize(rdp->ctx, (uint32_t)gdi->width, (uint32_t)gdi->height);
}

// The server announced a size, by a new graphics output or by deactivating and
// reactivating the session. Both end up here.
static void size_answered(fairlead_rdp *rdp, uint32_t width, uint32_t height, bool changed)
{
	// While someone signs in, Windows announces the size it already has once more, and a
	// request from that moment is lost. So that is no answer.
	if (rdp->size_pending && !changed && (width != rdp->sent_width || height != rdp->sent_height)) {
		rdp->repeat_at_ms = MIN(rdp->repeat_at_ms, now_ns() / 1000000 + SIZE_AGAIN_MS);
		return;
	}
	if (rdp->unanswered > 0)
		rdp->unanswered--;
	// Another size than asked for is an older request's answer if one is still open;
	// otherwise the server chose it, and that is its answer.
	const bool fits = width == rdp->sent_width && height == rdp->sent_height;
	if (!rdp->size_pending || (!fits && rdp->unanswered > 0))
		return;
	rdp->size_pending = false;
	rdp->unanswered = 0;
	pthread_mutex_lock(&rdp->lock);
	if (rdp->want_width == rdp->sent_width && rdp->want_height == rdp->sent_height &&
	    rdp->want_scale == rdp->sent_scale)
		rdp->size_wanted = false;
	pthread_mutex_unlock(&rdp->lock);
}

static BOOL desktop_resize(rdpContext *context)
{
	const UINT32 width = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
	const UINT32 height = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
	fairlead_rdp *rdp = owner_of(context);
	const rdpGdi *gdi = context->gdi;
	if (!desktop_fits(width, height)) {
		refuse_picture(context);
		return FALSE;
	}
	const bool changed = (uint32_t)gdi->width != width || (uint32_t)gdi->height != height;
	if (!gdi_resize(context->gdi, width, height)) // keeps the picture if nothing changed
		return FALSE;
	size_answered(rdp, width, height, changed);
	if (!freerdp_is_active_state(context))
		rdp->reactivated = true;
	if (changed) {
		rdp->resized_at_ms = now_ns() / 1000000;
		start_picture(rdp);
		report_size(rdp, gdi);
	}
	return TRUE;
}

static BOOL cursor_new(rdpContext *context, rdpPointer *pointer)
{
	cursor_t *cursor = (cursor_t *)pointer;
	if (pointer->width == 0 || pointer->height == 0 || pointer->width > MAX_CURSOR_SIZE ||
	    pointer->height > MAX_CURSOR_SIZE)
		return FALSE;
	cursor->pixels = calloc((size_t)pointer->width * pointer->height, 4);
	if (!cursor->pixels)
		return FALSE;
	return freerdp_image_copy_from_pointer_data(
	    cursor->pixels, PIXEL_FORMAT_BGRA32, pointer->width * 4, 0, 0, pointer->width,
	    pointer->height, pointer->xorMaskData, pointer->lengthXorMask, pointer->andMaskData,
	    pointer->lengthAndMask, pointer->xorBpp, &context->gdi->palette);
}

static void cursor_free(rdpContext *context, rdpPointer *pointer)
{
	(void)context;
	cursor_t *cursor = (cursor_t *)pointer;
	free(cursor->pixels);
	cursor->pixels = NULL;
}

static BOOL cursor_set(rdpContext *context, rdpPointer *pointer)
{
	fairlead_rdp *rdp = owner_of(context);
	const cursor_t *cursor = (const cursor_t *)pointer;
	if (rdp->callbacks.cursor && cursor->pixels) {
		const fairlead_rdp_cursor shown = {
			.kind = FAIRLEAD_RDP_CURSOR_IMAGE,
			.pixels = cursor->pixels,
			.width = pointer->width,
			.height = pointer->height,
			.hotspot_x = MIN(pointer->xPos, pointer->width - 1),
			.hotspot_y = MIN(pointer->yPos, pointer->height - 1),
		};
		rdp->callbacks.cursor(rdp->ctx, &shown);
	}
	return TRUE;
}

static BOOL cursor_simple(rdpContext *context, fairlead_rdp_cursor_kind kind)
{
	fairlead_rdp *rdp = owner_of(context);
	if (rdp->callbacks.cursor)
		rdp->callbacks.cursor(rdp->ctx, &(fairlead_rdp_cursor){ .kind = kind });
	return TRUE;
}

static BOOL cursor_hide(rdpContext *context)
{
	return cursor_simple(context, FAIRLEAD_RDP_CURSOR_HIDDEN);
}

static BOOL cursor_default(rdpContext *context)
{
	return cursor_simple(context, FAIRLEAD_RDP_CURSOR_DEFAULT);
}

// Moving the Mac's own pointer because a server says so is not wanted.
static BOOL cursor_position(rdpContext *context, UINT32 x, UINT32 y)
{
	(void)context, (void)x, (void)y;
	return TRUE;
}

// MARK: Graphics pipeline limits

static rdpContext *graphics_context(RdpgfxClientContext *gfx)
{
	return ((rdpGdi *)gfx->custom)->context;
}

static UINT limited_reset(RdpgfxClientContext *gfx, const RDPGFX_RESET_GRAPHICS_PDU *reset)
{
	rdpContext *context = graphics_context(gfx);
	if (!desktop_fits(reset->width, reset->height)) {
		refuse_picture(context);
		return ERROR_INVALID_DATA;
	}
	return owner_of(context)->graphics->reset(gfx, reset);
}

static UINT limited_remove(RdpgfxClientContext *gfx, const RDPGFX_DELETE_SURFACE_PDU *surface)
{
	graphics_t *g = owner_of(graphics_context(gfx))->graphics;
	g->surface_pixels -= g->surfaces[surface->surfaceId];
	g->surfaces[surface->surfaceId] = 0;
	return g->remove(gfx, surface);
}

static UINT limited_create(RdpgfxClientContext *gfx, const RDPGFX_CREATE_SURFACE_PDU *surface)
{
	rdpContext *context = graphics_context(gfx);
	graphics_t *g = owner_of(context)->graphics;
	// FreeRDP has just called limited_remove for this id, in case it was in use.
	const uint32_t pixels = (uint32_t)surface->width * surface->height + ITEM_EXTRA_PIXELS;
	if (!desktop_fits(surface->width, surface->height) ||
	    g->surface_pixels + pixels > MAX_SURFACE_PIXELS) {
		refuse_picture(context);
		return ERROR_INVALID_DATA;
	}
	const UINT result = g->create(gfx, surface);
	if (result == CHANNEL_RC_OK) {
		g->surfaces[surface->surfaceId] = pixels;
		g->surface_pixels += pixels;
	}
	return result;
}

static UINT limited_evict(RdpgfxClientContext *gfx, const RDPGFX_EVICT_CACHE_ENTRY_PDU *entry)
{
	graphics_t *g = owner_of(graphics_context(gfx))->graphics;
	g->cache_pixels -= g->cached[entry->cacheSlot];
	g->cached[entry->cacheSlot] = 0;
	return g->evict(gfx, entry);
}

static UINT limited_store(RdpgfxClientContext *gfx, const RDPGFX_SURFACE_TO_CACHE_PDU *store)
{
	rdpContext *context = graphics_context(gfx);
	graphics_t *g = owner_of(context)->graphics;
	const RECTANGLE_16 *rect = &store->rectSrc;
	const uint32_t width = rect->right > rect->left ? rect->right - rect->left : 0;
	const uint32_t height = rect->bottom > rect->top ? rect->bottom - rect->top : 0;
	const uint32_t pixels = width * height + ITEM_EXTRA_PIXELS;
	if (g->cache_pixels - g->cached[store->cacheSlot] + pixels > MAX_CACHE_PIXELS) {
		refuse_picture(context);
		return ERROR_INVALID_DATA;
	}
	const UINT result = g->store(gfx, store); // empties the slot first, by limited_evict
	if (result == CHANNEL_RC_OK) {
		g->cached[store->cacheSlot] = pixels;
		g->cache_pixels += pixels;
	}
	return result;
}

static bool limit_graphics(fairlead_rdp *rdp, RdpgfxClientContext *gfx)
{
	free(rdp->graphics);
	graphics_t *g = rdp->graphics = calloc(1, sizeof(*g));
	if (!g)
		return false;
	g->reset = gfx->ResetGraphics;
	g->create = gfx->CreateSurface;
	g->remove = gfx->DeleteSurface;
	g->store = gfx->SurfaceToCache;
	g->evict = gfx->EvictCacheEntry;
	gfx->ResetGraphics = limited_reset;
	gfx->CreateSurface = limited_create;
	gfx->DeleteSurface = limited_remove;
	gfx->SurfaceToCache = limited_store;
	gfx->EvictCacheEntry = limited_evict;
	return true;
}

// MARK: Clipboard, server side (these run on FreeRDP's clipboard thread)

// Takes the files away; `lock` is held. `tell` = the app did not ask for this, so it hears
// about an offer that was still open.
static void drop_files(fairlead_rdp *rdp, bool tell)
{
	if (!tell) {
		rdp->files_answer = false;
	} else if (rdp->file_entries && !rdp->files_accepted) {
		rdp->files_answer = true;
		rdp->files_answer_good = false;
		rdp->files_answer_offer = rdp->file_offer;
		SetEvent(rdp->wake);
	}
	wipe_free_bytes(rdp->file_list, rdp->file_list_len);
	free(rdp->file_entries);
	rdp->file_list = NULL;
	rdp->file_entries = NULL;
	rdp->file_list_len = rdp->file_count = 0;
	rdp->file_list_number = 0;
	rdp->files_accepted = false;
}

static UINT clip_server_capabilities(CliprdrClientContext *clip,
                                     const CLIPRDR_CAPABILITIES *capabilities)
{
	fairlead_rdp *rdp = clip->custom;
	// FreeRDP passes on exactly one set, of this type.
	const CLIPRDR_GENERAL_CAPABILITY_SET *general =
	    (const CLIPRDR_GENERAL_CAPABILITY_SET *)capabilities->capabilitySets;
	pthread_mutex_lock(&rdp->lock);
	rdp->clip_flags = general->generalFlags;
	pthread_mutex_unlock(&rdp->lock);
	return CHANNEL_RC_OK;
}

static UINT clip_monitor_ready(CliprdrClientContext *clip, const CLIPRDR_MONITOR_READY *ready)
{
	(void)ready;
	fairlead_rdp *rdp = clip->custom;
	// FreeRDP leaves out what the server did not announce. Without the flags for files it ends
	// the connection if the server asks for one anyway.
	const uint32_t for_files = CB_STREAM_FILECLIP_ENABLED | CB_FILECLIP_NO_FILE_PATHS |
	                           CB_CAN_LOCK_CLIPDATA | CB_HUGE_FILE_SUPPORT_ENABLED;
	CLIPRDR_GENERAL_CAPABILITY_SET general = {
		.capabilitySetType = CB_CAPSTYPE_GENERAL,
		.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN,
		.version = CB_CAPS_VERSION_2,
		.generalFlags = CB_USE_LONG_FORMAT_NAMES | (rdp->callbacks.read_file ? for_files : 0),
	};
	const CLIPRDR_CAPABILITIES capabilities = { .cCapabilitiesSets = 1,
		                                        .capabilitySets =
		                                            (CLIPRDR_CAPABILITY_SET *)&general };
	const UINT result = clip->ClientCapabilities(clip, &capabilities);
	pthread_mutex_lock(&rdp->lock);
	// The server's clipboard started, perhaps again: it knows of no earlier list or lock.
	drop_files(rdp, true);
	rdp->lists_sent = rdp->lists_answered = 0;
	memset(rdp->file_locks, 0, sizeof(rdp->file_locks));
	// The names of the formats for files do not fit into the short form.
	const uint32_t needed = CB_STREAM_FILECLIP_ENABLED | CB_USE_LONG_FORMAT_NAMES;
	rdp->clip_takes_files = rdp->callbacks.read_file && (rdp->clip_flags & needed) == needed;
	rdp->clip_ready = rdp->clip_offer = true; // the protocol wants a list now, even if empty
	SetEvent(rdp->wake);
	pthread_mutex_unlock(&rdp->lock);
	return result;
}

static UINT clip_ask(CliprdrClientContext *clip)
{
	const CLIPRDR_FORMAT_DATA_REQUEST request = { .requestedFormatId = CF_UNICODETEXT };
	return clip->ClientFormatDataRequest(clip, &request);
}

// Every list of the server is accepted through this, also one with nothing but files, which
// FreeRDP does not show to clip_server_formats.
static UINT clip_accept_list(CliprdrClientContext *clip,
                             const CLIPRDR_FORMAT_LIST_RESPONSE *response)
{
	fairlead_rdp *rdp = clip->custom;
	pthread_mutex_lock(&rdp->lock);
	// The server's clipboard has new content. If it has not accepted our files yet, they are
	// newer than that.
	if (rdp->files_accepted)
		drop_files(rdp, true);
	pthread_mutex_unlock(&rdp->lock);
	return rdp->clip_accept_list(clip, response);
}

static UINT clip_server_formats(CliprdrClientContext *clip, const CLIPRDR_FORMAT_LIST *list)
{
	fairlead_rdp *rdp = clip->custom;
	const CLIPRDR_FORMAT_LIST_RESPONSE response = { .common.msgType = CB_FORMAT_LIST_RESPONSE,
		                                            .common.msgFlags = CB_RESPONSE_OK };
	const UINT result = clip->ClientFormatListResponse(clip, &response);
	if (result != CHANNEL_RC_OK)
		return result;

	// The server's clipboard has new content, so it has no use for our older text.
	pthread_mutex_lock(&rdp->lock);
	if (!rdp->clip_offer) {
		wipe_free_bytes(rdp->clip_local, rdp->clip_local_len);
		rdp->clip_local = NULL;
		rdp->clip_local_len = 0;
	}
	pthread_mutex_unlock(&rdp->lock);

	bool text = false;
	for (UINT32 i = 0; i < list->numFormats; i++)
		text = text || list->formats[i].formatId == CF_UNICODETEXT;
	if (!text || !rdp->callbacks.clipboard)
		return CHANNEL_RC_OK;
	pthread_mutex_lock(&rdp->lock);
	const bool ask = !rdp->clip_asked;
	rdp->clip_asked = true;
	rdp->clip_ask_again = !ask;
	pthread_mutex_unlock(&rdp->lock);
	return ask ? clip_ask(clip) : CHANNEL_RC_OK;
}

// Copies UTF-16 text up to the first NUL, with \r\n as \n and unpaired surrogates as
// U+FFFD. `text` may be unaligned. NULL if there is no memory.
static uint16_t *clean_text(const void *text, size_t units, size_t *clean_units)
{
	uint16_t *clean = malloc((units + 1) * 2);
	if (!clean)
		return NULL;
	memcpy(clean, text, units * 2);
	size_t out = 0;
	for (size_t i = 0; i < units && clean[i] != 0; i++) {
		const uint16_t unit = clean[i], next = i + 1 < units ? clean[i + 1] : 0;
		if (unit == '\r' && next == '\n')
			continue;
		if ((unit & 0xFC00) == 0xD800 && (next & 0xFC00) == 0xDC00) {
			clean[out++] = unit;
			clean[out++] = next;
			i++;
		} else {
			clean[out++] = (unit & 0xF800) == 0xD800 ? 0xFFFD : unit;
		}
	}
	memset_s(clean + out, (units + 1 - out) * 2, 0, (units + 1 - out) * 2);
	*clean_units = out;
	return clean;
}

static UINT clip_server_data(CliprdrClientContext *clip, const CLIPRDR_FORMAT_DATA_RESPONSE *data)
{
	fairlead_rdp *rdp = clip->custom;
	const size_t len = data->common.dataLen;
	const bool good = (data->common.msgFlags & CB_RESPONSE_OK) &&
	                  !(data->common.msgFlags & CB_RESPONSE_FAIL) && data->requestedFormatData &&
	                  len > 0 && len % 2 == 0 && len <= MAX_CLIPBOARD_BYTES + 2;
	size_t units = 0;
	uint16_t *text = good ? clean_text(data->requestedFormatData, len / 2, &units) : NULL;

	pthread_mutex_lock(&rdp->lock);
	const bool expected = rdp->clip_asked;
	const bool again = expected && rdp->clip_ask_again;
	rdp->clip_asked = again;
	rdp->clip_ask_again = false;
	if (expected && !again && text && units > 0) { // `again`: this text is already outdated
		wipe_free_bytes(rdp->clip_remote, rdp->clip_remote_units * 2);
		rdp->clip_remote = text;
		rdp->clip_remote_units = units;
		SHA256((const uint8_t *)text, units * 2, rdp->clip_remote_hash);
		rdp->clip_remote_seen = true;
		text = NULL;
		SetEvent(rdp->wake);
	}
	pthread_mutex_unlock(&rdp->lock);
	wipe_free_bytes(text, text ? (len / 2 + 1) * 2 : 0);
	return again ? clip_ask(clip) : CHANNEL_RC_OK;
}

// Requests are only noted here and answered by send_clipboard_answer, which waits until the
// answer before is on its way. Otherwise a server could make us pile up answers in memory.
static UINT clip_server_wants_data(CliprdrClientContext *clip,
                                   const CLIPRDR_FORMAT_DATA_REQUEST *request)
{
	fairlead_rdp *rdp = clip->custom;
	pthread_mutex_lock(&rdp->lock);
	// Servers ask for one thing at a time.
	const bool room = rdp->data_request_count < MAX_DATA_REQUESTS;
	if (room)
		rdp->data_requests[rdp->data_request_count++] = request->requestedFormatId;
	SetEvent(rdp->wake);
	pthread_mutex_unlock(&rdp->lock);
	return room ? CHANNEL_RC_OK : ERROR_INVALID_DATA; // which ends the connection
}

static UINT clip_server_answers_list(CliprdrClientContext *clip,
                                     const CLIPRDR_FORMAT_LIST_RESPONSE *response)
{
	fairlead_rdp *rdp = clip->custom;
	const bool good = (response->common.msgFlags & CB_RESPONSE_OK) &&
	                  !(response->common.msgFlags & CB_RESPONSE_FAIL);
	pthread_mutex_lock(&rdp->lock);
	if (rdp->lists_answered != rdp->lists_sent) { // otherwise it answers nothing
		rdp->lists_answered++;
		if (rdp->file_entries && !rdp->files_accepted &&
		    rdp->file_list_number == rdp->lists_answered) {
			if (good) {
				rdp->files_accepted = true;
				rdp->files_answer = rdp->files_answer_good = true;
				rdp->files_answer_offer = rdp->file_offer;
				SetEvent(rdp->wake);
			} else {
				drop_files(rdp, true);
			}
		}
	}
	pthread_mutex_unlock(&rdp->lock);
	return CHANNEL_RC_OK;
}

// A lock is meant to keep files readable after the clipboard has changed. Ours keeps nothing:
// it only notes which offer the server's number stands for, so that a copy still running from
// an older offer fails instead of continuing with the bytes of a newer one.
static UINT clip_server_locks(CliprdrClientContext *clip, const CLIPRDR_LOCK_CLIPBOARD_DATA *lock)
{
	fairlead_rdp *rdp = clip->custom;
	pthread_mutex_lock(&rdp->lock);
	size_t slot = MAX_LOCKS;
	for (size_t i = 0; i < MAX_LOCKS; i++)
		if (rdp->file_locks[i].used && rdp->file_locks[i].id == lock->clipDataId)
			slot = i;
	if (slot == MAX_LOCKS) { // the oldest one goes
		slot = rdp->next_file_lock;
		rdp->next_file_lock = (slot + 1) % MAX_LOCKS;
	}
	rdp->file_locks[slot].used = true;
	rdp->file_locks[slot].id = lock->clipDataId;
	rdp->file_locks[slot].offer = rdp->file_list_number != 0 ? rdp->file_offer : 0;
	pthread_mutex_unlock(&rdp->lock);
	return CHANNEL_RC_OK;
}

static UINT clip_server_unlocks(CliprdrClientContext *clip,
                                const CLIPRDR_UNLOCK_CLIPBOARD_DATA *unlock)
{
	fairlead_rdp *rdp = clip->custom;
	pthread_mutex_lock(&rdp->lock);
	for (size_t i = 0; i < MAX_LOCKS; i++)
		if (rdp->file_locks[i].used && rdp->file_locks[i].id == unlock->clipDataId)
			rdp->file_locks[i].used = false;
	pthread_mutex_unlock(&rdp->lock);
	return CHANNEL_RC_OK;
}

static UINT clip_server_wants_file(CliprdrClientContext *clip,
                                   const CLIPRDR_FILE_CONTENTS_REQUEST *request)
{
	fairlead_rdp *rdp = clip->custom;
	pthread_mutex_lock(&rdp->lock);
	// Late requests are normal. Asking when there never were files, or asking for ever more
	// without waiting for answers, is not: that ends the connection.
	const bool fair = rdp->file_offer != 0 && rdp->file_request_count < MAX_FILE_REQUESTS;
	if (fair) {
		bool current = rdp->file_entries && rdp->files_accepted;
		if (request->haveClipDataId && (rdp->clip_flags & CB_CAN_LOCK_CLIPDATA)) {
			bool known = false;
			for (size_t i = 0; i < MAX_LOCKS; i++)
				known = known || (rdp->file_locks[i].used &&
				                  rdp->file_locks[i].id == request->clipDataId &&
				                  rdp->file_locks[i].offer == rdp->file_offer);
			current = current && known;
		}
		const size_t last = (rdp->file_request_first + rdp->file_request_count++) %
		                    MAX_FILE_REQUESTS;
		rdp->file_requests[last] = (file_request){
			.stream = request->streamId,
			.index = request->listIndex,
			.flags = request->dwFlags,
			.length = request->cbRequested,
			.offer = current ? rdp->file_offer : 0,
			.offset = (uint64_t)request->nPositionHigh << 32 | request->nPositionLow,
		};
		pthread_cond_broadcast(&rdp->files_changed);
	}
	pthread_mutex_unlock(&rdp->lock);
	return fair ? CHANNEL_RC_OK : ERROR_INVALID_DATA;
}

// MARK: Clipboard, reading files (on a thread of its own)

// Whether this offer may still be read; `lock` is held.
static bool still_offered(const fairlead_rdp *rdp, uint32_t offer)
{
	return offer != 0 && offer == rdp->file_offer && rdp->file_entries && rdp->connected &&
	       !rdp->cancelled && !rdp->files_stopped;
}

// `lock` is held, but not while read_file() runs.
static file_answer answer_file_request(fairlead_rdp *rdp, const file_request *request)
{
	file_answer answer = { .ready = true, .stream = request->stream, .offer = request->offer };
	if (!still_offered(rdp, request->offer) || request->index >= rdp->file_count ||
	    rdp->file_entries[request->index].folder)
		return answer;
	const uint64_t size = rdp->file_entries[request->index].size;

	if (request->flags == FILECONTENTS_SIZE) {
		if (request->length != sizeof(size) || request->offset != 0)
			return answer;
		answer.data = malloc(sizeof(size));
		if (answer.data) {
			memcpy(answer.data, &size, sizeof(size));
			answer.len = sizeof(size);
			answer.good = true;
		}
		return answer;
	}
	if (request->flags != FILECONTENTS_RANGE || request->offset > size)
		return answer;
	const uint64_t len = MIN(size - request->offset, request->length);
	if (len > MAX_FILE_PART)
		return answer;
	if (len == 0) { // the end
		answer.good = true;
		return answer;
	}
	answer.data = malloc(len);
	answer.len = len;
	size_t done = 0;
	while (answer.data && done < len && still_offered(rdp, request->offer)) {
		const uint32_t wanted = (uint32_t)MIN(len - done, MAX_READ);
		pthread_mutex_unlock(&rdp->lock);
		const int64_t got = rdp->callbacks.read_file(rdp->ctx, request->offer, request->index,
		                                             request->offset + done, answer.data + done,
		                                             wanted);
		pthread_mutex_lock(&rdp->lock);
		// Also when the file has become shorter: a copy that fails is better than a wrong one.
		if (got <= 0 || got > wanted)
			break;
		done += (size_t)got;
	}
	answer.good = answer.data && done == len;
	return answer;
}

static void forget_file_answer(file_answer *answer)
{
	wipe_free_bytes(answer->data, answer->len);
	*answer = (file_answer){ 0 };
}

static void *file_thread(void *argument)
{
	fairlead_rdp *rdp = argument;
	pthread_setname_np("Fairlead RDP files");
	pthread_mutex_lock(&rdp->lock);
	while (!rdp->files_stopped) {
		// One answer at a time, so that no more than a few parts are ever in memory.
		if (rdp->file_request_count == 0 || rdp->file_answer.ready) {
			pthread_cond_wait(&rdp->files_changed, &rdp->lock);
			continue;
		}
		const file_request request = rdp->file_requests[rdp->file_request_first];
		rdp->file_request_first = (rdp->file_request_first + 1) % MAX_FILE_REQUESTS;
		rdp->file_request_count--;
		const file_answer answer = answer_file_request(rdp, &request);
		rdp->file_answer = answer;
		SetEvent(rdp->wake);
	}
	pthread_mutex_unlock(&rdp->lock);
	return NULL;
}

// Withdraws the files for good, without waiting for a read_file() that is running.
static void end_files(fairlead_rdp *rdp)
{
	pthread_mutex_lock(&rdp->lock);
	drop_files(rdp, false);
	rdp->files_stopped = true;
	pthread_cond_broadcast(&rdp->files_changed);
	pthread_mutex_unlock(&rdp->lock);
}

// The same, and waits.
static void stop_files(fairlead_rdp *rdp)
{
	end_files(rdp);
	pthread_mutex_lock(&rdp->lock);
	const bool runs = rdp->file_thread_runs;
	rdp->file_thread_runs = false;
	pthread_mutex_unlock(&rdp->lock);
	if (runs)
		pthread_join(rdp->file_thread, NULL);
	forget_file_answer(&rdp->file_answer);
}

// MARK: Clipboard, our side (on the connection's thread)

static void send_clipboard_offer(fairlead_rdp *rdp)
{
	pthread_mutex_lock(&rdp->lock);
	const bool offer = rdp->clip && rdp->clip_ready && rdp->clip_offer;
	const bool has_text = rdp->clip_local != NULL, has_files = rdp->file_entries != NULL;
	if (offer) {
		rdp->clip_offer = false;
		rdp->lists_sent++;
		if (has_files)
			rdp->file_list_number = rdp->lists_sent;
	}
	pthread_mutex_unlock(&rdp->lock);
	if (!offer)
		return;
	CLIPRDR_FORMAT text = { .formatId = CF_UNICODETEXT };
	CLIPRDR_FORMAT files[] = { { FORMAT_FILE_LIST, "FileGroupDescriptorW" },
		                       { FORMAT_FILE_CONTENTS, "FileContents" } };
	const CLIPRDR_FORMAT_LIST list = { .common.msgType = CB_FORMAT_LIST,
		                               .numFormats = has_files ? 2 : has_text ? 1 : 0,
		                               .formats = has_files ? files : &text };
	(void)rdp->clip->ClientFormatList(rdp->clip, &list);
}

static void send_data_answer(fairlead_rdp *rdp, uint32_t format)
{
	uint8_t *copy = NULL;
	size_t len = 0;
	pthread_mutex_lock(&rdp->lock);
	const bool files = format == FORMAT_FILE_LIST && rdp->file_list_number != 0;
	const uint8_t *data = files                      ? rdp->file_list
	                      : format == CF_UNICODETEXT ? rdp->clip_local
	                                                 : NULL;
	if (data) {
		len = files ? rdp->file_list_len : rdp->clip_local_len;
		copy = malloc(len);
		if (copy)
			memcpy(copy, data, len);
	}
	pthread_mutex_unlock(&rdp->lock);
	const CLIPRDR_FORMAT_DATA_RESPONSE response = {
		.common.msgType = CB_FORMAT_DATA_RESPONSE,
		.common.msgFlags = copy ? CB_RESPONSE_OK : CB_RESPONSE_FAIL,
		.common.dataLen = copy ? (UINT32)len : 0,
		.requestedFormatData = copy,
	};
	(void)rdp->clip->ClientFormatDataResponse(rdp->clip, &response);
	wipe_free_bytes(copy, len);
}

// Sends the next answer the server waits for, unless FreeRDP still has something to send.
// Then its event wakes run_session again.
static void send_clipboard_answer(fairlead_rdp *rdp, rdpContext *context)
{
	const HANDLE unsent = freerdp_channels_get_event_handle(context->instance);
	if (!rdp->clip || WaitForSingleObject(unsent, 0) == WAIT_OBJECT_0)
		return;
	pthread_mutex_lock(&rdp->lock);
	if (rdp->data_request_count > 0) {
		const uint32_t format = rdp->data_requests[0];
		rdp->data_request_count--;
		memmove(rdp->data_requests, rdp->data_requests + 1,
		        rdp->data_request_count * sizeof(rdp->data_requests[0]));
		pthread_mutex_unlock(&rdp->lock);
		send_data_answer(rdp, format);
		return;
	}
	file_answer answer = rdp->file_answer;
	rdp->file_answer = (file_answer){ 0 };
	const bool good = answer.good && still_offered(rdp, answer.offer);
	pthread_cond_broadcast(&rdp->files_changed);
	pthread_mutex_unlock(&rdp->lock);
	if (answer.ready) {
		const CLIPRDR_FILE_CONTENTS_RESPONSE response = {
			.common.msgType = CB_FILECONTENTS_RESPONSE,
			.common.msgFlags = good ? CB_RESPONSE_OK : CB_RESPONSE_FAIL,
			.streamId = answer.stream,
			.cbRequested = good ? (UINT32)answer.len : 0,
			.requestedData = answer.data,
		};
		(void)rdp->clip->ClientFileContentsResponse(rdp->clip, &response);
	}
	forget_file_answer(&answer);
}

static void report_files_offered(fairlead_rdp *rdp)
{
	pthread_mutex_lock(&rdp->lock);
	const bool answered = rdp->files_answer, good = rdp->files_answer_good;
	const uint32_t offer = rdp->files_answer_offer;
	rdp->files_answer = false;
	pthread_mutex_unlock(&rdp->lock);
	if (answered && rdp->callbacks.files_offered)
		rdp->callbacks.files_offered(rdp->ctx, offer, good);
}

static void deliver_clipboard(fairlead_rdp *rdp)
{
	pthread_mutex_lock(&rdp->lock);
	uint16_t *text = rdp->clip_remote;
	const size_t units = rdp->clip_remote_units;
	rdp->clip_remote = NULL;
	rdp->clip_remote_units = 0;
	pthread_mutex_unlock(&rdp->lock);
	if (text && rdp->callbacks.clipboard)
		rdp->callbacks.clipboard(rdp->ctx, text, units);
	wipe_free_bytes(text, units * 2);
}

static void forget_clipboard(fairlead_rdp *rdp)
{
	pthread_mutex_lock(&rdp->lock);
	wipe_free_bytes(rdp->clip_local, rdp->clip_local_len);
	wipe_free_bytes(rdp->clip_remote, rdp->clip_remote_units * 2);
	rdp->clip_local = NULL;
	rdp->clip_remote = NULL;
	rdp->clip_local_len = rdp->clip_remote_units = 0;
	pthread_mutex_unlock(&rdp->lock);
}

bool fairlead_rdp_set_clipboard(fairlead_rdp *rdp, const uint16_t *utf16, size_t units)
{
	if (!rdp || (!utf16 && units > 0) || units > FAIRLEAD_RDP_CLIPBOARD_MAX_UNITS ||
	    !rdp->options.share_clipboard)
		return false;

	size_t clean_units = 0;
	uint16_t *clean = units > 0 ? clean_text(utf16, units, &clean_units) : NULL;
	if (units > 0 && !clean)
		return false;
	uint8_t hash[SHA256_DIGEST_LENGTH] = { 0 };
	size_t line_ends = 0;
	if (clean)
		SHA256((const uint8_t *)clean, clean_units * 2, hash);
	for (size_t i = 0; i < clean_units; i++)
		line_ends += clean[i] == '\n';

	const size_t len = (clean_units + line_ends + 1) * 2;
	uint16_t *windows = clean_units > 0 && len <= MAX_CLIPBOARD_BYTES + 2 ? malloc(len) : NULL;
	bool taken = windows || clean_units == 0;
	if (windows) {
		size_t out = 0;
		for (size_t i = 0; i < clean_units; i++) {
			if (clean[i] == '\n')
				windows[out++] = '\r';
			windows[out++] = clean[i];
		}
		windows[out] = 0;
	}
	wipe_free_bytes(clean, clean ? (units + 1) * 2 : 0);

	pthread_mutex_lock(&rdp->lock);
	taken = taken && rdp->connected;
	const bool echo = windows && rdp->clip_remote_seen &&
	                  memcmp(hash, rdp->clip_remote_hash, sizeof(hash)) == 0;
	if (taken && !echo) {
		wipe_free_bytes(rdp->clip_local, rdp->clip_local_len);
		rdp->clip_local = (uint8_t *)windows;
		rdp->clip_local_len = windows ? len : 0;
		rdp->clip_remote_seen = false;
		rdp->clip_offer = true;
		drop_files(rdp, false);
		windows = NULL;
		SetEvent(rdp->wake);
	}
	pthread_mutex_unlock(&rdp->lock);
	wipe_free_bytes(windows, windows ? len : 0);
	return taken;
}

// MARK: Clipboard, offering files

// Converts UTF-8 to at most `max` units of UTF-16. Returns 0 if it is too long or not valid.
static size_t utf16_name(const char *name, uint16_t *to, size_t max)
{
	size_t units = 0;
	const uint8_t *in = (const uint8_t *)name;
	while (*in) {
		const uint8_t first = *in++;
		const int more = first < 0x80 ? 0 : first >> 5 == 6 ? 1 : first >> 4 == 14 ? 2
		                                                      : first >> 3 == 30 ? 3
		                                                                        : -1;
		if (more < 0)
			return 0;
		uint32_t code = more == 0 ? first : first & (0x3Fu >> more);
		for (int i = 0; i < more; i++) {
			if (*in >> 6 != 2) // also at the end
				return 0;
			code = code << 6 | (*in++ & 0x3F);
		}
		static const uint32_t least[] = { 0, 0x80, 0x800, 0x10000 };
		if (code < least[more] || code > 0x10FFFF || code >> 11 == 0x1B)
			return 0;
		if (units + (code > 0xFFFF ? 2 : 1) > max)
			return 0;
		if (code > 0xFFFF) {
			to[units++] = (uint16_t)(0xD7C0 + (code >> 10));
			to[units++] = (uint16_t)(0xDC00 + (code & 0x3FF));
		} else {
			to[units++] = (uint16_t)code;
		}
	}
	return units;
}

// Windows opens a device for these names, whatever follows a dot.
static bool names_device(const uint16_t *part, size_t len)
{
	size_t end = 0;
	while (end < len && part[end] != '.')
		end++;
	while (end > 0 && part[end - 1] == ' ')
		end--;
	char base[8] = { 0 };
	if (end < 3 || end >= sizeof(base))
		return false;
	for (size_t i = 0; i < end; i++) {
		const uint16_t unit = part[i];
		base[i] = unit >= 'a' && unit <= 'z' ? (char)(unit - 32)
		          : unit == 0xB9             ? '1' // superscript digits count as digits
		          : unit == 0xB2             ? '2'
		          : unit == 0xB3             ? '3'
		          : unit < 0x80              ? (char)unit
		                                     : '?';
	}
	static const char *const devices[] = { "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" };
	for (size_t i = 0; i < sizeof(devices) / sizeof(devices[0]); i++)
		if (strcmp(base, devices[i]) == 0)
			return true;
	return end == 4 && base[3] >= '1' && base[3] <= '9' &&
	       (strncmp(base, "COM", 3) == 0 || strncmp(base, "LPT", 3) == 0);
}

static bool part_is_allowed(const uint16_t *part, size_t len)
{
	if (len == 0 || len > 255 || part[len - 1] == '.' || part[len - 1] == ' ')
		return false; // covers "." and ".." too
	for (size_t i = 0; i < len; i++)
		if (part[i] < 0x20 || (part[i] < 0x80 && strchr("<>:\"/\\|?*", part[i])))
			return false;
	return !names_device(part, len);
}

// Turns / into \ and refuses what must not or cannot be a relative path on Windows.
static bool windows_path(uint16_t *name, size_t len)
{
	size_t start = 0;
	for (size_t i = 0; i <= len; i++) {
		if (i < len && name[i] != '/')
			continue;
		if (!part_is_allowed(name + start, i - start))
			return false;
		if (i < len)
			name[i] = '\\';
		start = i + 1;
	}
	return true;
}

static locale_t unicode_locale;

static void make_unicode_locale(void)
{
	unicode_locale = newlocale(LC_CTYPE_MASK, "UTF-8", NULL);
}

// One unit at a time, as Windows compares file names.
static uint16_t upper_case(uint16_t unit)
{
	static pthread_once_t once = PTHREAD_ONCE_INIT;
	pthread_once(&once, make_unicode_locale);
	const wint_t upper = unicode_locale ? towupper_l(unit, unicode_locale) : towupper(unit);
	return upper <= 0xFFFF ? (uint16_t)upper : unit;
}

typedef struct {
	uint16_t name[MAX_FILE_NAME]; // in upper case, because Windows does not tell them apart
	size_t len, index;
	bool folder;
} sorted_name;

static int compare_names(const void *a, const void *b)
{
	const sorted_name *x = a, *y = b;
	const int order = memcmp(x->name, y->name, MIN(x->len, y->len) * 2);
	return order != 0 ? order : (x->len > y->len) - (x->len < y->len);
}

// No name twice, and every folder in a name is on the list, before what is in it.
static bool names_fit_together(sorted_name *names, size_t count)
{
	qsort(names, count, sizeof(*names), compare_names);
	for (size_t i = 0; i < count; i++) {
		if (i > 0 && compare_names(&names[i - 1], &names[i]) == 0)
			return false;
		sorted_name parent = names[i];
		while (parent.len > 0 && parent.name[parent.len - 1] != '\\')
			parent.len--;
		if (parent.len == 0)
			continue;
		parent.len--;
		const sorted_name *found = bsearch(&parent, names, count, sizeof(*names), compare_names);
		if (!found || !found->folder || found->index > names[i].index)
			return false;
	}
	return true;
}

// The list as MS-RDPECLIP 2.2.5.2.3 wants it: the number of files, then a FILEDESCRIPTORW each.
static bool describe_files(const fairlead_rdp_file *files, size_t count, uint8_t *list,
                           file_entry *entries, sorted_name *names)
{
	_Static_assert(sizeof(FILEDESCRIPTORW) == 592, "as on the wire");
	const uint32_t number = (uint32_t)count;
	memcpy(list, &number, 4);
	for (size_t i = 0; i < count; i++) {
		FILEDESCRIPTORW file = { .dwFlags = FD_ATTRIBUTES | FD_FILESIZE | FD_WRITESTIME |
			                                FD_PROGRESSUI };
		uint16_t name[MAX_FILE_NAME + 1] = { 0 };
		const size_t len = files[i].name ? utf16_name(files[i].name, name, MAX_FILE_NAME) : 0;
		const uint64_t size = files[i].folder ? 0 : files[i].size;
		if (len == 0 || !windows_path(name, len) || size > INT64_MAX)
			return false;
		memcpy(file.cFileName, name, sizeof(name));
		file.dwFileAttributes = files[i].folder ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL;
		file.nFileSizeHigh = (DWORD)(size >> 32);
		file.nFileSizeLow = (DWORD)size;
		// Tenths of microseconds since 1601, up to the year 9999
		const int64_t from_1601 = 11644473600, last = 253402300799;
		const uint64_t time =
		    (uint64_t)(MAX(MIN(files[i].modified, last), -from_1601) + from_1601) * 10000000;
		file.ftLastWriteTime.dwHighDateTime = (DWORD)(time >> 32);
		file.ftLastWriteTime.dwLowDateTime = (DWORD)time;
		memcpy(list + 4 + i * sizeof(file), &file, sizeof(file));

		entries[i] = (file_entry){ .size = size, .folder = files[i].folder };
		names[i] = (sorted_name){ .len = len, .index = i, .folder = files[i].folder };
		for (size_t j = 0; j < len; j++)
			names[i].name[j] = upper_case(name[j]);
	}
	return names_fit_together(names, count);
}

uint32_t fairlead_rdp_offer_files(fairlead_rdp *rdp, const fairlead_rdp_file *files, size_t count)
{
	if (!rdp || !files || count == 0 || count > FAIRLEAD_RDP_MAX_FILES ||
	    !rdp->options.share_clipboard)
		return 0;
	const size_t list_len = 4 + count * sizeof(FILEDESCRIPTORW);
	uint8_t *list = malloc(list_len);
	file_entry *entries = calloc(count, sizeof(*entries));
	sorted_name *names = calloc(count, sizeof(*names));
	bool good = list && entries && names && describe_files(files, count, list, entries, names);
	wipe_free_bytes(names, count * sizeof(*names));
	bool huge = false;
	for (size_t i = 0; good && i < count; i++)
		huge = huge || entries[i].size > UINT32_MAX;

	uint32_t offer = 0;
	pthread_mutex_lock(&rdp->lock);
	good = good && rdp->connected && !rdp->cancelled && !rdp->files_stopped && rdp->clip_ready &&
	       rdp->clip_takes_files &&
	       (!huge || (rdp->clip_flags & CB_HUGE_FILE_SUPPORT_ENABLED));
	if (good && !rdp->file_thread_runs)
		good = rdp->file_thread_runs =
		    pthread_create(&rdp->file_thread, NULL, file_thread, rdp) == 0;
	if (good) {
		drop_files(rdp, false);
		wipe_free_bytes(rdp->clip_local, rdp->clip_local_len);
		rdp->clip_local = NULL;
		rdp->clip_local_len = 0;
		rdp->clip_remote_seen = false;
		rdp->file_entries = entries;
		rdp->file_count = count;
		rdp->file_list = list;
		rdp->file_list_len = list_len;
		if (++rdp->file_offer == 0)
			rdp->file_offer = 1;
		offer = rdp->file_offer;
		rdp->clip_offer = true;
		entries = NULL;
		list = NULL;
		SetEvent(rdp->wake);
	}
	pthread_mutex_unlock(&rdp->lock);
	free(entries);
	wipe_free_bytes(list, list_len);
	return offer;
}

void fairlead_rdp_withdraw_files(fairlead_rdp *rdp)
{
	if (!rdp)
		return;
	pthread_mutex_lock(&rdp->lock);
	if (rdp->file_entries) {
		rdp->clip_offer = true; // an empty list
		SetEvent(rdp->wake);
	}
	drop_files(rdp, false);
	pthread_mutex_unlock(&rdp->lock);
}

// MARK: FreeRDP life cycle

// Drops channel messages that are too long, instead of collecting them in memory. Every
// part of a message carries the total, so the whole message is skipped.
static BOOL limit_channel_data(freerdp *instance, UINT16 channel, const BYTE *data, size_t size,
                               UINT32 flags, size_t total)
{
	if (total > MAX_CHANNEL_MESSAGE) {
		fairlead_rdp *rdp = owner_of(instance->context);
		pthread_mutex_lock(&rdp->lock);
		rdp->clip_asked = rdp->clip_ask_again = false; // it may have been the answer
		pthread_mutex_unlock(&rdp->lock);
		return TRUE;
	}
	// Command 4 of the channel that carries the dynamic ones: "close". Others may look the
	// same, which only means that channel_disconnected is a bit more patient.
	owner_of(instance->context)->server_closes_channel = size > 0 && data[0] >> 4 == 4;
	const BOOL ok = ((context_t *)instance->context)
	                    ->receive_channel_data(instance, channel, data, size, flags, total);
	owner_of(instance->context)->server_closes_channel = false;
	return ok;
}

// The only place a connection is opened, also for FreeRDP's own retries.
static int connect_socket(rdpContext *context, rdpSettings *settings, const char *host, int port,
                          DWORD timeout)
{
	const char *path = owner_of(context)->options.connect_path;
	// FreeRDP takes a name that starts with "/" as a Unix socket, and then tries nothing else.
	const int fd = ((context_t *)context)->tcp_connect(context, settings, path ? path : host, port,
	                                                   timeout);
	const int seconds = LOST_AFTER;
	// Keep-alive probes only cover a quiet connection. When data is under way, macOS would
	// retry for minutes; this ends that as quickly.
	if (fd >= 0 && !path)
		(void)setsockopt(fd, IPPROTO_TCP, TCP_RXT_CONNDROPTIME, &seconds, sizeof(seconds));
	return fd;
}

static void set_can_resize(fairlead_rdp *rdp, bool can)
{
	pthread_mutex_lock(&rdp->lock);
	const bool changed = rdp->can_resize != can;
	rdp->can_resize = can;
	pthread_mutex_unlock(&rdp->lock);
	if (changed && rdp->callbacks.resizable)
		rdp->callbacks.resizable(rdp->ctx, can);
}

static UINT display_caps(DispClientContext *disp, UINT32 monitors, UINT32 factor_a, UINT32 factor_b)
{
	fairlead_rdp *rdp = disp->custom;
	rdp->max_area = (uint64_t)MIN(monitors, 1024) * MIN(factor_a, 65536) * MIN(factor_b, 65536);
	set_can_resize(rdp, true); // a size may be waiting; run_session looks at it next
	return CHANNEL_RC_OK;
}

static void channel_connected(void *context, const ChannelConnectedEventArgs *event)
{
	fairlead_rdp *rdp = owner_of(context);
	if (strcmp(event->name, DISP_DVC_CHANNEL_NAME) == 0) {
		rdp->disp = event->pInterface;
		rdp->disp->custom = rdp;
		rdp->disp->DisplayControlCaps = display_caps;
	} else if (strcmp(event->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
		rdp->clip = event->pInterface;
		rdp->clip->custom = rdp;
		rdp->clip->MonitorReady = clip_monitor_ready;
		rdp->clip->ServerFormatList = clip_server_formats;
		rdp->clip->ServerFormatDataRequest = clip_server_wants_data;
		rdp->clip->ServerFormatDataResponse = clip_server_data;
		rdp->clip->ServerCapabilities = clip_server_capabilities;
		rdp->clip->ServerFormatListResponse = clip_server_answers_list;
		rdp->clip->ServerLockClipboardData = clip_server_locks;
		rdp->clip->ServerUnlockClipboardData = clip_server_unlocks;
		rdp->clip->ServerFileContentsRequest = clip_server_wants_file;
		rdp->clip_accept_list = rdp->clip->ClientFormatListResponse;
		rdp->clip->ClientFormatListResponse = clip_accept_list;
	} else {
		freerdp_client_OnChannelConnectedEventHandler(context, event);
		if (strcmp(event->name, RDPGFX_DVC_CHANNEL_NAME) == 0 &&
		    !limit_graphics(rdp, event->pInterface))
			refuse_picture(context);
	}
}

static void channel_disconnected(void *context, const ChannelDisconnectedEventArgs *event)
{
	fairlead_rdp *rdp = owner_of(context);
	if (strcmp(event->name, DISP_DVC_CHANNEL_NAME) == 0) {
		rdp->disp = NULL;
		set_can_resize(rdp, false);
	} else if (strcmp(event->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
		rdp->clip = NULL;
	} else {
		// FreeRDP closes the graphics channel when the server sends something invalid there,
		// for example a size of 0. The picture would then stand still for ever.
		if (strcmp(event->name, RDPGFX_DVC_CHANNEL_NAME) == 0 && !rdp->server_closes_channel &&
		    is_connected(rdp))
			refuse_picture(context);
		freerdp_client_OnChannelDisconnectedEventHandler(context, event);
	}
}

static BOOL pre_connect(freerdp *instance)
{
	fairlead_rdp *rdp = owner_of(instance->context);
	// freerdp_connect has just cleared its abort event, so a disconnect from before that
	// must be noticed here.
	if (is_cancelled(rdp) || !apply_settings(rdp, instance->context->settings))
		return FALSE;

	context_t *own = (context_t *)instance->context;
	if (!own->tcp_connect) {
		rdpTransportIo io = *freerdp_get_io_callbacks(instance->context);
		own->tcp_connect = io.TCPConnect;
		io.TCPConnect = connect_socket;
		own->receive_channel_data = instance->ReceiveChannelData;
		instance->ReceiveChannelData = limit_channel_data;
		if (!freerdp_set_io_callbacks(instance->context, &io))
			return FALSE;
	}
	return PubSub_SubscribeChannelConnected(instance->context->pubSub, channel_connected) >= 0 &&
	       PubSub_SubscribeChannelDisconnected(instance->context->pubSub,
	                                           channel_disconnected) >= 0;
}

static BOOL post_connect(freerdp *instance)
{
	rdpContext *context = instance->context;
	fairlead_rdp *rdp = owner_of(context);

	// Logged in, so the password is no longer needed. FreeRDP clears a string's memory
	// before releasing it.
	if (!freerdp_settings_set_string(context->settings, FreeRDP_Password, NULL))
		return FALSE;
	// Cannot happen; if it ever does, do not show a session that skipped the checks.
	if (!rdp->certificate_accepted || !protocol_allowed(rdp, context->settings))
		return FALSE;

	if (!desktop_fits(freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth),
	                  freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight))) {
		refuse_picture(context);
		return FALSE;
	}
	if (!gdi_init(instance, PIXEL_FORMAT_BGRX32))
		return FALSE;
	const rdpPointer pointer = {
		.size = sizeof(cursor_t),
		.New = cursor_new,
		.Free = cursor_free,
		.Set = cursor_set,
		.SetNull = cursor_hide,
		.SetDefault = cursor_default,
		.SetPosition = cursor_position,
	};
	graphics_register_pointer(context->graphics, &pointer);
	context->update->BeginPaint = begin_paint;
	context->update->EndPaint = end_paint;
	context->update->DesktopResize = desktop_resize;
	rdp->sent_scale = rdp->options.scale_percent;
	start_picture(rdp);
	report_size(rdp, context->gdi);
	return TRUE;
}

static void post_disconnect(freerdp *instance)
{
	PubSub_UnsubscribeChannelConnected(instance->context->pubSub, channel_connected);
	PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub, channel_disconnected);
	gdi_free(instance);
}

static BOOL ignore_session_info(rdpContext *context, UINT32 type, const void *data)
{
	(void)context, (void)type, (void)data;
	return TRUE;
}

// Runs after FreeRDP's client library installed its own callbacks, several of which use
// the terminal. Every one of them is replaced or removed.
static BOOL client_new(freerdp *instance, rdpContext *context)
{
	instance->PreConnect = pre_connect;
	instance->PostConnect = post_connect;
	instance->PostDisconnect = post_disconnect;
	instance->VerifyX509Certificate = verify_x509;
	instance->VerifyCertificateEx = refuse_certificate;
	instance->VerifyChangedCertificateEx = refuse_changed_certificate;
	instance->AuthenticateEx = authenticate;
	instance->Redirect = refuse_redirect;
	instance->ChooseSmartcard = NULL;
	instance->PresentGatewayMessage = NULL;
	instance->LogonErrorInfo = NULL;
	instance->GetAccessToken = NULL;
	instance->RetryDialog = NULL;
	context->update->SaveSessionInfo = ignore_session_info;
	return TRUE;
}

static void silence_logging(void)
{
	WLog_SetLogLevel(WLog_GetRoot(), WLOG_OFF);
}

static fairlead_rdp_error classify(fairlead_rdp *rdp, UINT32 code, bool was_connected)
{
	pthread_mutex_lock(&rdp->lock);
	const bool cancelled = rdp->cancelled, timed_out = rdp->timed_out;
	pthread_mutex_unlock(&rdp->lock);

	if (cancelled)
		return FAIRLEAD_RDP_ERROR_CANCELLED;
	if (rdp->picture_refused)
		return FAIRLEAD_RDP_ERROR_PICTURE_REFUSED;
	if (rdp->redirect_refused)
		return FAIRLEAD_RDP_ERROR_REDIRECT_REFUSED;
	if (rdp->certificate_refused)
		return FAIRLEAD_RDP_ERROR_CERTIFICATE_REFUSED;
	if (rdp->no_credentials)
		return FAIRLEAD_RDP_ERROR_LOGIN;
	if (timed_out)
		return FAIRLEAD_RDP_ERROR_TIMEOUT;
	if (GET_FREERDP_ERROR_CLASS(code) == FREERDP_ERROR_ERRINFO_CLASS)
		return FAIRLEAD_RDP_ERROR_ENDED_BY_SERVER;
	if (was_connected)
		return FAIRLEAD_RDP_ERROR_CONNECTION_LOST;

	switch (code) {
	case FREERDP_ERROR_PRE_CONNECT_FAILED:
	case FREERDP_ERROR_POST_CONNECT_FAILED:
		return FAIRLEAD_RDP_ERROR_INTERNAL;
	case FREERDP_ERROR_DNS_ERROR:
	case FREERDP_ERROR_DNS_NAME_NOT_FOUND:
		return FAIRLEAD_RDP_ERROR_HOST_NOT_FOUND;
	case FREERDP_ERROR_CONNECT_FAILED:
	case FREERDP_ERROR_CONNECT_TARGET_BOOTING:
		return FAIRLEAD_RDP_ERROR_UNREACHABLE;
	case FREERDP_ERROR_CONNECT_ACTIVATION_TIMEOUT:
		return FAIRLEAD_RDP_ERROR_TIMEOUT;
	case FREERDP_ERROR_SECURITY_NEGO_CONNECT_FAILED:
	case FREERDP_ERROR_CONNECT_HYBRID_REQUIRED_BY_SERVER:
		return FAIRLEAD_RDP_ERROR_SECURITY_REFUSED;
	case FREERDP_ERROR_TLS_CONNECT_FAILED:
		return rdp->certificate_accepted ? FAIRLEAD_RDP_ERROR_CONNECTION_LOST
		                                 : FAIRLEAD_RDP_ERROR_TLS;
	case FREERDP_ERROR_AUTHENTICATION_FAILED:
	case FREERDP_ERROR_INSUFFICIENT_PRIVILEGES:
	case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED:
	case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
	case FREERDP_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED:
	case FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED:
	case FREERDP_ERROR_CONNECT_CLIENT_REVOKED:
	case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
	case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
	case FREERDP_ERROR_CONNECT_ACCESS_DENIED:
	case FREERDP_ERROR_CONNECT_ACCOUNT_RESTRICTION:
	case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
	case FREERDP_ERROR_CONNECT_ACCOUNT_EXPIRED:
	case FREERDP_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED:
	case FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS:
	case FREERDP_ERROR_CONNECT_NTLM_BLOCKED:
		return FAIRLEAD_RDP_ERROR_LOGIN;
	default:
		return FAIRLEAD_RDP_ERROR_CONNECTION_LOST;
	}
}

static const char *detail(fairlead_rdp *rdp, fairlead_rdp_error error, UINT32 code)
{
	if (error == FAIRLEAD_RDP_ERROR_LOGIN) {
		switch (code) {
		case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED:
		case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
		case FREERDP_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED:
			return "The password has expired and must be changed.";
		case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
			return "The account is locked.";
		case FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED:
		case FREERDP_ERROR_CONNECT_ACCOUNT_EXPIRED:
			return "The account is disabled or has expired.";
		case FREERDP_ERROR_INSUFFICIENT_PRIVILEGES:
		case FREERDP_ERROR_CONNECT_ACCOUNT_RESTRICTION:
		case FREERDP_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED:
			return "This account is not allowed to connect remotely.";
		default:
			break;
		}
		if (rdp->no_credentials)
			return "A user name and password are needed.";
	}
	if (error == FAIRLEAD_RDP_ERROR_ENDED_BY_SERVER) {
		switch (GET_FREERDP_ERROR_TYPE(code)) {
		case ERRINFO_IDLE_TIMEOUT:
		case ERRINFO_IDLE_SESSION_LIMIT:
			return "The session was idle for too long.";
		case ERRINFO_LOGON_TIMEOUT:
			return "The session reached its time limit.";
		case ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION:
			return "Someone else connected to this session.";
		case ERRINFO_SERVER_DENIED_CONNECTION:
			return "The computer refused the connection.";
		case ERRINFO_SERVER_INSUFFICIENT_PRIVILEGES:
			return "This account is not allowed to connect remotely.";
		case ERRINFO_LOGOFF_BY_USER:
			return "The session was signed out.";
		case ERRINFO_SERVER_SHUTDOWN:
		case ERRINFO_SERVER_REBOOT:
			return "The computer is shutting down or restarting.";
		default:
			break;
		}
	}
	if (error == FAIRLEAD_RDP_ERROR_SECURITY_REFUSED && rdp->options.restricted_admin)
		return "The computer does not offer Network Level Authentication with restricted admin, "
		       "which this connection requires.";
	if (error == FAIRLEAD_RDP_ERROR_TLS && rdp->options.require_tls13)
		return "The computer does not support TLS 1.3, which this connection requires.";
	if (error == FAIRLEAD_RDP_ERROR_SECURITY_REFUSED && !rdp->options.allow_no_nla)
		return "The computer does not offer Network Level Authentication, which this "
		       "connection requires.";
	return fairlead_rdp_error_text(error);
}

// MARK: Threads

// Ends a connection attempt that takes too long, and repeats a cancel until it has worked:
// FreeRDP clears its abort event in some places, which could swallow a single one.
static void *watchdog(void *argument)
{
	fairlead_rdp *rdp = argument;
	pthread_mutex_lock(&rdp->lock);
	while (!rdp->finished) {
		if (!rdp->connected && !rdp->deciding && !rdp->cancelled && now_ns() >= rdp->deadline_ns)
			rdp->timed_out = true;
		const bool stop = rdp->cancelled || rdp->timed_out;
		if (stop && rdp->context)
			freerdp_abort_connect_context(rdp->context);
		if (stop || !rdp->connected) {
			const struct timespec tick = { .tv_nsec = 100 * 1000 * 1000 };
			pthread_cond_timedwait_relative_np(&rdp->changed, &rdp->lock, &tick);
		} else {
			pthread_cond_wait(&rdp->changed, &rdp->lock);
		}
	}
	pthread_mutex_unlock(&rdp->lock);
	return NULL;
}

// Sends the wanted size if this is the moment. Returns after how many milliseconds to look
// again, or INFINITE if only an event can change anything.
static DWORD send_size(fairlead_rdp *rdp, rdpContext *context)
{
	pthread_mutex_lock(&rdp->lock);
	// More than the server's own limit would be ignored by it.
	if (rdp->max_area >= 200 * 200 && (uint64_t)rdp->want_width * rdp->want_height > rdp->max_area)
		rdp->want_height = (uint32_t)MAX(rdp->max_area / rdp->want_width, 200);
	const bool wanted = rdp->size_wanted && rdp->can_resize;
	const uint32_t width = rdp->want_width, height = rdp->want_height, scale = rdp->want_scale;
	const uint64_t since = rdp->want_since_ms;
	pthread_mutex_unlock(&rdp->lock);
	if (!wanted || !rdp->disp || !freerdp_is_active_state(context))
		return INFINITE;

	const bool same_size = (uint32_t)context->gdi->width == width &&
	                       (uint32_t)context->gdi->height == height;
	const bool repeated = rdp->size_pending && width == rdp->sent_width &&
	                      height == rdp->sent_height && scale == rdp->sent_scale;
	const bool nothing_to_do = !rdp->size_pending && same_size && scale == rdp->sent_scale;
	const uint64_t now = now_ns() / 1000000;
	const bool settled = now - since >= SIZE_SETTLED_MS;
	uint64_t due = repeated ? rdp->repeat_at_ms
	                        : rdp->sent_at_ms + (rdp->size_pending && !settled
	                                                 ? SIZE_OVERTAKE_MS
	                                                 : FAIRLEAD_RDP_RESIZE_INTERVAL_MS);
	if (!settled && !rdp->complete)
		due = MAX(due, rdp->resized_at_ms + SIZE_PICTURE_MS);
	if (!nothing_to_do && due > now)
		return (DWORD)(settled ? due - now : MIN(due - now, since + SIZE_SETTLED_MS - now));

	if (repeated && rdp->sent_attempts >= SIZE_ATTEMPTS) { // give up
		rdp->size_pending = false;
		rdp->unanswered = 0;
	} else if (!nothing_to_do) {
		// Millimetres at the usual 96 dots per inch. Values outside 10 ... 10000 are invalid.
		const uint32_t dots = 96 * scale;
		DISPLAY_CONTROL_MONITOR_LAYOUT layout = {
			.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY,
			.Width = width,
			.Height = height,
			.PhysicalWidth = MAX(MIN(width * 2540 / dots, 10000), 10),
			.PhysicalHeight = MAX(MIN(height * 2540 / dots, 10000), 10),
			.Orientation = ORIENTATION_LANDSCAPE,
			.DesktopScaleFactor = scale,
			.DeviceScaleFactor = scale >= 180 ? 180 : scale >= 140 ? 140 : 100,
		};
		(void)rdp->disp->SendMonitorLayout(rdp->disp, 1, &layout);
		rdp->sent_attempts = repeated ? rdp->sent_attempts + 1 : 1;
		rdp->sent_width = width;
		rdp->sent_height = height;
		rdp->sent_scale = scale;
		rdp->sent_at_ms = now;
		rdp->repeat_at_ms = now + SIZE_REPEAT_MS;
		// If only the scale changed there may be no answer to wait for.
		rdp->size_pending = rdp->size_pending || !same_size;
		if (rdp->size_pending) {
			rdp->unanswered++;
			return SIZE_REPEAT_MS;
		}
	}
	// Done, unless a newer wish came in meanwhile; then its event wakes us.
	pthread_mutex_lock(&rdp->lock);
	if (rdp->want_width == width && rdp->want_height == height && rdp->want_scale == scale)
		rdp->size_wanted = false;
	pthread_mutex_unlock(&rdp->lock);
	return INFINITE;
}

static bool send_event(rdpInput *input, const input_event *e)
{
	switch (e->type) {
	case INPUT_MOUSE:
		return freerdp_input_send_mouse_event(input, e->flags, e->a, e->b);
	case INPUT_MOUSE_EXTENDED:
		return freerdp_input_send_extended_mouse_event(input, e->flags, e->a, e->b);
	case INPUT_KEY:
		return freerdp_input_send_keyboard_event_ex(input, e->flags & 1, (e->flags & 2) != 0, e->a);
	case INPUT_UNICODE:
		return freerdp_input_send_unicode_keyboard_event(input, e->flags, e->a);
	case INPUT_FOCUS:
		return freerdp_input_send_focus_in_event(input, e->flags);
	}
	return true;
}

// Remembers keys and mouse buttons that were just released, see repeat_releases.
static void note_release(fairlead_rdp *rdp, const input_event *e)
{
	bool down;
	uint16_t what; // which key or button
	const uint16_t buttons = PTR_FLAGS_BUTTON1 | PTR_FLAGS_BUTTON2 | PTR_FLAGS_BUTTON3;
	if (e->type == INPUT_KEY) {
		what = e->a;
		down = e->flags & 1;
	} else if (e->type == INPUT_MOUSE && (e->flags & buttons)) {
		what = e->flags & buttons;
		down = e->flags & PTR_FLAGS_DOWN;
	} else if (e->type == INPUT_MOUSE_EXTENDED) {
		what = e->flags & (PTR_XFLAGS_BUTTON1 | PTR_XFLAGS_BUTTON2);
		down = e->flags & PTR_XFLAGS_DOWN;
	} else {
		return;
	}
	for (int i = 0; i < RELEASES; i++)
		if (rdp->releases[i].event.type == e->type && rdp->releases[i].what == what)
			rdp->releases[i].at_ms = 0;
	if (!down) {
		rdp->releases[rdp->next_release] =
		    (release_t){ .event = *e, .what = what, .at_ms = now_ns() / 1000000 };
		rdp->next_release = (rdp->next_release + 1) % RELEASES;
	}
}

// A server that deactivates the session to change its size ignores what is on its way at
// that moment. A lost release would leave a key or button held down, so the latest ones
// are sent again; releasing something twice does nothing.
static void repeat_releases(fairlead_rdp *rdp, rdpInput *input)
{
	const uint64_t now = now_ns() / 1000000;
	for (int i = 0; i < RELEASES; i++)
		if (rdp->releases[i].at_ms != 0 && now - rdp->releases[i].at_ms < 2000)
			(void)send_event(input, &rdp->releases[i].event);
}

static bool send_queued(fairlead_rdp *rdp, rdpInput *input)
{
	pthread_mutex_lock(&rdp->lock);
	input_event *events = rdp->queue;
	const size_t count = rdp->queue_len;
	rdp->queue = NULL;
	rdp->queue_len = rdp->queue_cap = 0;
	pthread_mutex_unlock(&rdp->lock);

	if (rdp->reactivated)
		repeat_releases(rdp, input);
	rdp->reactivated = false;
	bool ok = true;
	for (size_t i = 0; ok && i < count; i++) {
		note_release(rdp, &events[i]);
		ok = send_event(input, &events[i]);
	}
	// May hold typed passwords.
	if (events)
		memset_s(events, count * sizeof(*events), 0, count * sizeof(*events));
	free(events);
	return ok;
}

static void run_session(fairlead_rdp *rdp, rdpContext *context)
{
	DWORD timeout = 0;
	while (!freerdp_shall_disconnect_context(context)) {
		HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { rdp->wake };
		const DWORD count = freerdp_get_event_handles(context, &handles[1],
		                                              MAXIMUM_WAIT_OBJECTS - 1);
		if (count == 0)
			break;
		if (WaitForMultipleObjects(count + 1, handles, FALSE, timeout) == WAIT_FAILED)
			break;
		ResetEvent(rdp->wake); // before looking at what it stands for, so nothing is missed
		if (!freerdp_check_event_handles(context))
			break;
		// While a server deactivates and reactivates the session to change its size, FreeRDP
		// throws input away. Keep it, or a released key would stay down on the server.
		if (freerdp_is_active_state(context)) {
			if (!send_queued(rdp, context->input))
				break;
			send_clipboard_offer(rdp);
			send_clipboard_answer(rdp, context);
		}
		timeout = send_size(rdp, context);
		deliver_clipboard(rdp);
		report_files_offered(rdp);
	}
}

static void destroy(fairlead_rdp *rdp)
{
	wipe_free(&rdp->password, rdp->password_len);
	free(rdp->host);
	free(rdp->username);
	free(rdp->domain);
	free(rdp->folder);
	free(rdp->folder_name);
	free(rdp->balance);
	free(rdp->program);
	free(rdp->program_folder);
	free(rdp->path);
	if (rdp->queue)
		memset_s(rdp->queue, rdp->queue_cap * sizeof(input_event), 0,
		         rdp->queue_cap * sizeof(input_event));
	free(rdp->queue);
	if (rdp->wake)
		CloseHandle(rdp->wake);
	region16_uninit(&rdp->painted);
	free(rdp->graphics);
	pthread_cond_destroy(&rdp->changed);
	pthread_cond_destroy(&rdp->files_changed);
	pthread_mutex_destroy(&rdp->lock);
	memset_s(rdp, sizeof(*rdp), 0, sizeof(*rdp)); // the last keys
	free(rdp);
}

static void *connection_thread(void *argument)
{
	fairlead_rdp *rdp = argument;
	pthread_setname_np("Fairlead RDP");
	pthread_mutex_lock(&rdp->lock);
	rdp->self = pthread_self();
	rdp->running = true;
	pthread_mutex_unlock(&rdp->lock);
	report(rdp, FAIRLEAD_RDP_STATE_CONNECTING, FAIRLEAD_RDP_OK, "");

	RDP_CLIENT_ENTRY_POINTS entry = {
		.Size = sizeof(RDP_CLIENT_ENTRY_POINTS),
		.Version = RDP_CLIENT_INTERFACE_VERSION,
		.ContextSize = sizeof(context_t),
		.ClientNew = client_new,
	};
	fairlead_rdp_error error = FAIRLEAD_RDP_ERROR_INTERNAL;
	const char *message = NULL;
	pthread_t watcher;
	const bool watched = pthread_create(&watcher, NULL, watchdog, rdp) == 0;
	rdpContext *context = watched ? freerdp_client_context_new(&entry) : NULL;
	if (context) {
		((context_t *)context)->owner = rdp;
		pthread_mutex_lock(&rdp->lock);
		rdp->context = context;
		pthread_mutex_unlock(&rdp->lock);

		const bool connected = freerdp_connect(context->instance);
		if (connected) {
			pthread_mutex_lock(&rdp->lock);
			rdp->connected = true;
			pthread_cond_signal(&rdp->changed);
			pthread_mutex_unlock(&rdp->lock);
			report(rdp, FAIRLEAD_RDP_STATE_CONNECTED, FAIRLEAD_RDP_OK, "");
			run_session(rdp, context);
		}
		UINT32 code = freerdp_get_last_error(context);
		if (connected && code == FREERDP_ERROR_SUCCESS) {
			// Ended without a failure: the server's own reason, if it gave one.
			const UINT32 reason = freerdp_error_info(context->instance);
			if (reason != ERRINFO_SUCCESS)
				code = MAKE_FREERDP_ERROR(ERRINFO, reason);
			else if (freerdp_get_disconnect_ultimatum(context) != 0)
				code = MAKE_FREERDP_ERROR(ERRINFO, ERRINFO_LOGOFF_BY_USER);
		}
		error = classify(rdp, code, connected);
		message = detail(rdp, error, code);

		pthread_mutex_lock(&rdp->lock);
		rdp->connected = false; // no more input
		drop_files(rdp, false);
		pthread_mutex_unlock(&rdp->lock);
		if (connected)
			freerdp_disconnect(context->instance); // a failed connect has done this itself
		(void)freerdp_settings_set_string(context->settings, FreeRDP_Password, NULL);
		pthread_mutex_lock(&rdp->lock);
		rdp->context = NULL;
		pthread_mutex_unlock(&rdp->lock);
		freerdp_client_context_free(context);
		end_files(rdp); // a hanging disk must not hide that the connection is gone
		forget_clipboard(rdp); // after FreeRDP's clipboard thread has ended
	}
	wipe_free(&rdp->password, rdp->password_len);

	pthread_mutex_lock(&rdp->lock);
	rdp->finished = true;
	pthread_cond_signal(&rdp->changed);
	pthread_mutex_unlock(&rdp->lock);
	if (watched)
		pthread_join(watcher, NULL);

	report(rdp, FAIRLEAD_RDP_STATE_CLOSED, error,
	       message ? message : fairlead_rdp_error_text(error));
	if (rdp->free_on_exit)
		destroy(rdp);
	return NULL;
}

// MARK: Public functions

// FreeRDP gives some names a special meaning: "/path" is a local socket, "|" an open file
// descriptor, "vsock://" a virtual machine. Only names and addresses are let through.
static bool host_is_plain(const char *host)
{
	static const char allowed[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
	                              "-._:%";
	const size_t len = strlen(host);
	return len > 0 && len <= 255 && strspn(host, allowed) == len && host[0] != '-';
}

static bool copy_text(char **to, const char *from)
{
	*to = from ? strdup(from) : NULL;
	return !from || *to;
}

static bool has_control_characters(const char *text)
{
	for (; *text; text++)
		if ((unsigned char)*text < 0x20 || *text == 0x7F)
			return true;
	return false;
}

// Contradictions are refused, so that no wish for more security is dropped silently.
static bool options_fit(const fairlead_rdp_options *o)
{
	const uint32_t depth = o->color_depth;
	if (depth != 8 && depth != 15 && depth != 16 && depth != 24 && depth != 32)
		return false;
	if (o->network_type > CONNECTION_TYPE_LAN || o->audio_quality > 2)
		return false;
	if (o->require_tls13 && o->allow_tls10)
		return false;
	if (o->restricted_admin && o->allow_no_nla)
		return false;
	if (o->play_audio && o->play_audio_on_server)
		return false;
	if (o->connect_path) {
		const size_t len = strlen(o->connect_path);
		if (o->connect_path[0] != '/' || len >= sizeof(((struct sockaddr_un *)0)->sun_path) ||
		    has_control_characters(o->connect_path))
			return false;
	}
	// One line, because it goes into the first packet.
	if (o->load_balance_info && has_control_characters(o->load_balance_info))
		return false;
	return !o->load_balance_info || strlen(o->load_balance_info) <= 256;
}

fairlead_rdp *fairlead_rdp_create(const fairlead_rdp_options *options,
                                  const fairlead_rdp_callbacks *callbacks, void *ctx,
                                  fairlead_rdp_error *error)
{
	fairlead_rdp_error ignored;
	if (!error)
		error = &ignored;
	*error = FAIRLEAD_RDP_ERROR_INVALID_ARGUMENT;
	if (!options || !callbacks || !options->host || !options->username)
		return NULL;
	if (options->share_folder && options->share_folder[0] != '/')
		return NULL;

	fairlead_rdp *rdp = calloc(1, sizeof(*rdp));
	if (!rdp) {
		*error = FAIRLEAD_RDP_ERROR_INTERNAL;
		return NULL;
	}
	pthread_mutex_init(&rdp->lock, NULL);
	pthread_cond_init(&rdp->changed, NULL);
	pthread_cond_init(&rdp->files_changed, NULL);
	region16_init(&rdp->painted);
	rdp->callbacks = *callbacks;
	rdp->ctx = ctx;
	rdp->options = *options;

	static pthread_once_t once = PTHREAD_ONCE_INIT;
	pthread_once(&once, silence_logging);
	rdp->wake = CreateEvent(NULL, TRUE, FALSE, NULL);

	// "[::1]" is how people write IPv6 addresses next to a port
	const char *host = options->host;
	const size_t len = strlen(host);
	if (len > 2 && host[0] == '[' && host[len - 1] == ']')
		rdp->host = strndup(host + 1, len - 2);
	else
		rdp->host = strdup(host);

	const char *folder_name = options->share_folder_name ? options->share_folder_name : "Mac";
	if (!rdp->wake || !rdp->host || !copy_text(&rdp->username, options->username) ||
	    !copy_text(&rdp->domain, options->domain) ||
	    !copy_text(&rdp->folder, options->share_folder) ||
	    !copy_text(&rdp->folder_name, folder_name) ||
	    !copy_text(&rdp->balance, options->load_balance_info) ||
	    !copy_text(&rdp->program, options->start_program) ||
	    !copy_text(&rdp->program_folder, options->start_folder) ||
	    !copy_text(&rdp->path, options->connect_path)) {
		*error = FAIRLEAD_RDP_ERROR_INTERNAL;
		destroy(rdp);
		return NULL;
	}

	fairlead_rdp_options *o = &rdp->options;
	o->host = rdp->host;
	o->username = rdp->username;
	o->domain = rdp->domain;
	o->share_folder = rdp->folder;
	o->share_folder_name = rdp->folder_name;
	o->load_balance_info = rdp->balance;
	o->start_program = rdp->program;
	o->start_folder = rdp->program_folder;
	o->connect_path = rdp->path;
	if (o->color_depth == 0)
		o->color_depth = 32;
	if (o->network_type == 0)
		o->network_type = CONNECTION_TYPE_LAN;
	if (o->port == 0)
		o->port = 3389;
	if (o->width == 0 || o->height == 0) {
		o->width = 1280;
		o->height = 800;
	}
	if (o->scale_percent == 0)
		o->scale_percent = 100;
	if (o->keyboard_layout == 0)
		o->keyboard_layout = 0x409;
	if (o->connect_timeout_ms == 0)
		o->connect_timeout_ms = 30000;
	if (!host_is_plain(rdp->host) || o->width < DISPLAY_CONTROL_MIN_MONITOR_WIDTH ||
	    o->height < DISPLAY_CONTROL_MIN_MONITOR_HEIGHT ||
	    !desktop_fits(o->width, o->height) || o->scale_percent < 100 ||
	    o->scale_percent > 500 || !options_fit(o)) {
		destroy(rdp);
		return NULL;
	}
	*error = FAIRLEAD_RDP_OK;
	return rdp;
}

fairlead_rdp_error fairlead_rdp_connect(fairlead_rdp *rdp, const char *password,
                                        size_t password_len)
{
	if (!rdp || (!password && password_len > 0) || password_len > 4096 ||
	    (password_len > 0 && memchr(password, 0, password_len)))
		return FAIRLEAD_RDP_ERROR_INVALID_ARGUMENT;

	pthread_mutex_lock(&rdp->lock);
	const bool again = rdp->started;
	rdp->started = true;
	pthread_mutex_unlock(&rdp->lock);
	if (again)
		return FAIRLEAD_RDP_ERROR_INVALID_ARGUMENT;

	fairlead_rdp_error error = FAIRLEAD_RDP_ERROR_INTERNAL;
	rdp->password_len = password_len + 1;
	rdp->password = calloc(1, rdp->password_len);
	if (rdp->password) {
		if (password_len > 0)
			memcpy(rdp->password, password, password_len);
		rdp->password_len = password_len + 1;
		rdp->deadline_ns = now_ns() + (uint64_t)rdp->options.connect_timeout_ms * 1000000;

		pthread_attr_t attributes;
		pthread_attr_init(&attributes);
		pthread_attr_setstacksize(&attributes, 8 * 1024 * 1024);
		if (pthread_create(&rdp->thread, &attributes, connection_thread, rdp) == 0)
			error = FAIRLEAD_RDP_OK;
		pthread_attr_destroy(&attributes);
	}
	if (error != FAIRLEAD_RDP_OK) {
		wipe_free(&rdp->password, rdp->password_len);
		pthread_mutex_lock(&rdp->lock);
		rdp->started = false;
		pthread_mutex_unlock(&rdp->lock);
	}
	return error;
}

void fairlead_rdp_disconnect(fairlead_rdp *rdp)
{
	if (!rdp)
		return;
	pthread_mutex_lock(&rdp->lock);
	rdp->cancelled = true;
	drop_files(rdp, false);
	pthread_cond_signal(&rdp->changed);
	pthread_mutex_unlock(&rdp->lock);
}

void fairlead_rdp_free(fairlead_rdp *rdp)
{
	if (!rdp)
		return;
	pthread_mutex_lock(&rdp->lock);
	const bool started = rdp->started;
	const bool inside_callback = rdp->running && pthread_equal(pthread_self(), rdp->self);
	pthread_mutex_unlock(&rdp->lock);
	if (!started) {
		destroy(rdp);
		return;
	}
	fairlead_rdp_disconnect(rdp);
	if (inside_callback) {
		stop_files(rdp); // it uses the callbacks
		memset(&rdp->callbacks, 0, sizeof(rdp->callbacks));
		rdp->free_on_exit = true;
		pthread_detach(pthread_self());
		return;
	}
	pthread_join(rdp->thread, NULL);
	stop_files(rdp);
	destroy(rdp);
}

// MARK: Input

static void enqueue(fairlead_rdp *rdp, input_event event)
{
	if (!rdp)
		return;
	pthread_mutex_lock(&rdp->lock);
	if (rdp->connected && rdp->queue_len < MAX_QUEUED_INPUT) {
		input_event *last = rdp->queue_len ? &rdp->queue[rdp->queue_len - 1] : NULL;
		if (last && event.type == INPUT_MOUSE && event.flags == PTR_FLAGS_MOVE &&
		    last->type == INPUT_MOUSE && last->flags == PTR_FLAGS_MOVE) {
			*last = event; // only the newest position matters
		} else {
			if (rdp->queue_len == rdp->queue_cap) {
				// Not realloc, which could leave typed keys behind in freed memory.
				const size_t cap = rdp->queue_cap ? rdp->queue_cap * 2 : 32;
				input_event *bigger = calloc(cap, sizeof(*bigger));
				if (bigger) {
					const size_t old = rdp->queue_len * sizeof(*bigger);
					if (old > 0) {
						memcpy(bigger, rdp->queue, old);
						memset_s(rdp->queue, old, 0, old);
					}
					free(rdp->queue);
					rdp->queue = bigger;
					rdp->queue_cap = cap;
				}
			}
			if (rdp->queue_len < rdp->queue_cap)
				rdp->queue[rdp->queue_len++] = event;
		}
		SetEvent(rdp->wake);
	}
	pthread_mutex_unlock(&rdp->lock);
}

static uint16_t clamp16(uint32_t value)
{
	return value > UINT16_MAX ? UINT16_MAX : (uint16_t)value;
}

void fairlead_rdp_mouse_move(fairlead_rdp *rdp, uint32_t x, uint32_t y)
{
	enqueue(rdp, (input_event){ INPUT_MOUSE, PTR_FLAGS_MOVE, clamp16(x), clamp16(y) });
}

void fairlead_rdp_mouse_button(fairlead_rdp *rdp, fairlead_rdp_button button, bool down,
                               uint32_t x, uint32_t y)
{
	input_event event = { INPUT_MOUSE, down ? PTR_FLAGS_DOWN : 0, clamp16(x), clamp16(y) };
	switch (button) {
	case FAIRLEAD_RDP_BUTTON_LEFT:
		event.flags |= PTR_FLAGS_BUTTON1;
		break;
	case FAIRLEAD_RDP_BUTTON_RIGHT:
		event.flags |= PTR_FLAGS_BUTTON2;
		break;
	case FAIRLEAD_RDP_BUTTON_MIDDLE:
		event.flags |= PTR_FLAGS_BUTTON3;
		break;
	case FAIRLEAD_RDP_BUTTON_BACK:
	case FAIRLEAD_RDP_BUTTON_FORWARD:
		event.type = INPUT_MOUSE_EXTENDED;
		event.flags = (down ? PTR_XFLAGS_DOWN : 0) |
		              (button == FAIRLEAD_RDP_BUTTON_BACK ? PTR_XFLAGS_BUTTON1
		                                                  : PTR_XFLAGS_BUTTON2);
		break;
	default:
		return;
	}
	enqueue(rdp, event);
}

static void scroll_axis(fairlead_rdp *rdp, uint16_t axis, int32_t delta)
{
	delta = MAX(MIN(delta, 120 * 20), -120 * 20);
	while (delta != 0) {
		const int32_t step = MAX(MIN(delta, 255), -255);
		delta -= step;
		// The low 9 bits are the amount in two's complement; bit 8 is the sign.
		const uint16_t amount = (uint16_t)((uint32_t)step & 0x1FF);
		enqueue(rdp, (input_event){ INPUT_MOUSE, axis | amount, 0, 0 });
	}
}

void fairlead_rdp_scroll(fairlead_rdp *rdp, int32_t vertical, int32_t horizontal)
{
	scroll_axis(rdp, PTR_FLAGS_WHEEL, vertical);
	scroll_axis(rdp, PTR_FLAGS_HWHEEL, horizontal);
}

void fairlead_rdp_key(fairlead_rdp *rdp, uint16_t scancode, bool down, bool repeat)
{
	if (scancode != 0)
		enqueue(rdp, (input_event){ INPUT_KEY, (down ? 1 : 0) | (repeat ? 2 : 0), scancode, 0 });
}

void fairlead_rdp_unicode(fairlead_rdp *rdp, uint16_t utf16_unit, bool down)
{
	enqueue(rdp, (input_event){ INPUT_UNICODE, down ? 0 : KBD_FLAGS_RELEASE, utf16_unit, 0 });
}

void fairlead_rdp_focus(fairlead_rdp *rdp, bool caps_lock, bool num_lock)
{
	const uint16_t locks = (caps_lock ? KBD_SYNC_CAPS_LOCK : 0) | (num_lock ? KBD_SYNC_NUM_LOCK : 0);
	enqueue(rdp, (input_event){ INPUT_FOCUS, locks, 0, 0 });
}

uint16_t fairlead_rdp_scancode_for_mac_key(uint16_t mac_key_code)
{
	const DWORD key = GetVirtualKeyCodeFromKeycode(mac_key_code, WINPR_KEYCODE_TYPE_APPLE);
	const DWORD code = GetVirtualScanCodeFromVirtualKeyCode(key, WINPR_KBD_TYPE_IBM_ENHANCED);
	return (uint16_t)(code & 0x1FF);
}

void fairlead_rdp_request_size(fairlead_rdp *rdp, uint32_t width, uint32_t height,
                               uint32_t scale_percent)
{
	if (!rdp)
		return;
	width = MAX(MIN(width, FAIRLEAD_RDP_MAX_SIDE), DISPLAY_CONTROL_MIN_MONITOR_WIDTH);
	width &= ~1u; // the protocol wants an even width
	height = MAX(MIN(height, MIN(FAIRLEAD_RDP_MAX_SIDE, FAIRLEAD_RDP_MAX_PIXELS / width)),
	             DISPLAY_CONTROL_MIN_MONITOR_HEIGHT);
	pthread_mutex_lock(&rdp->lock);
	if (rdp->want_width != width || rdp->want_height != height)
		rdp->want_since_ms = now_ns() / 1000000;
	rdp->want_width = width;
	rdp->want_height = height;
	rdp->want_scale = scale_percent == 0 ? 100 : MAX(MIN(scale_percent, 500), 100);
	rdp->size_wanted = true;
	SetEvent(rdp->wake);
	pthread_mutex_unlock(&rdp->lock);
}

bool fairlead_rdp_can_resize(fairlead_rdp *rdp)
{
	if (!rdp)
		return false;
	pthread_mutex_lock(&rdp->lock);
	const bool can = rdp->can_resize;
	pthread_mutex_unlock(&rdp->lock);
	return can;
}
