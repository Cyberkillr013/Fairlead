// Tests for Sources/FairleadRDP against a small fake RDP server in the same process.
// Only 127.0.0.1, only made-up names and passwords. Run with Scripts/test-rdp.sh.
//
// The fake server speaks just enough: it answers the first packet (X.224) with a chosen
// security layer, does TLS with a certificate made here, and records what arrives.
#include "fairlead_rdp.h"

#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/sha.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>

#define USER "test-user-7f3a"
#define PASSWORD "fake-password-91c2"

static int failures, checks;
static const char *current = "";

#define CHECK(condition)                                                                    \
	do {                                                                                    \
		checks++;                                                                           \
		if (!(condition)) {                                                                 \
			failures++;                                                                     \
			printf("FAIL %s, line %d: %s\n", current, __LINE__, #condition);                \
		}                                                                                   \
	} while (0)

static double seconds(void)
{
	return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

static bool contains(const uint8_t *data, size_t len, const char *text)
{
	return memmem(data, len, text, strlen(text)) != NULL;
}

// MARK: Certificates

typedef struct {
	X509 *cert;
	EVP_PKEY *key;
	uint8_t sha256[32];
} identity;

static identity make_identity(const char *name, long from, long until, const identity *issuer)
{
	static long serial = 1000;
	identity id = { .cert = X509_new(), .key = EVP_RSA_gen(2048) };
	X509_set_version(id.cert, X509_VERSION_3);
	ASN1_INTEGER_set(X509_get_serialNumber(id.cert), ++serial);
	X509_gmtime_adj(X509_getm_notBefore(id.cert), from);
	X509_gmtime_adj(X509_getm_notAfter(id.cert), until);
	X509_set_pubkey(id.cert, id.key);
	X509_NAME *subject = X509_get_subject_name(id.cert);
	X509_NAME_add_entry_by_txt(subject, "CN", MBSTRING_ASC, (const uint8_t *)name, -1, -1, 0);
	X509_set_issuer_name(id.cert, issuer ? X509_get_subject_name(issuer->cert) : subject);
	char alt[256];
	snprintf(alt, sizeof(alt), "%s:%s", inet_addr(name) != INADDR_NONE ? "IP" : "DNS", name);
	X509_EXTENSION *ext = X509V3_EXT_conf_nid(NULL, NULL, NID_subject_alt_name, alt);
	X509_add_ext(id.cert, ext, -1);
	X509_EXTENSION_free(ext);
	X509_sign(id.cert, issuer ? issuer->key : id.key, EVP_sha256());

	uint8_t *der = NULL;
	const int len = i2d_X509(id.cert, &der);
	SHA256(der, (size_t)len, id.sha256);
	OPENSSL_free(der);
	return id;
}

static const long DAY = 86400;
static identity good, other, wrong_name, expired, future, authority, issued;

// MARK: Fake server

enum { ANSWER_NOTHING = -1, ANSWER_WITHOUT_CHOICE = -2, ANSWER_FAILURE = -3 };
enum { RDP = 0, SSL_ONLY = 1, HYBRID = 2, RDSTLS = 4, HYBRID_EX = 8 };

typedef struct {
	int answer; // selected protocol, or ANSWER_*
	uint32_t failure_code;
	const identity *id, *chain;
	int max_tls;      // 0 = newest
	bool silent_tls;  // answer X.224, then never speak TLS
	// results
	int listener;
	uint16_t port;
	pthread_t thread;
	atomic_bool stop;
	atomic_int connections, handshakes;
	uint8_t request[1024], secret[65536]; // first packet; everything received inside TLS
	size_t request_len, secret_len;
	uint8_t raw[4096]; // received after X.224 when the server chose no TLS
	size_t raw_len;
} server;

static ssize_t read_for(server *s, int fd, void *buffer, size_t len)
{
	for (;;) {
		const ssize_t n = recv(fd, buffer, len, 0);
		if (n >= 0 || errno != EAGAIN)
			return n;
		if (s->stop)
			return -1;
	}
}

static void serve_tls(server *s, int fd)
{
	SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
	SSL_CTX_set_security_level(ctx, 0);
	SSL_CTX_set_min_proto_version(ctx, TLS1_VERSION);
	SSL_CTX_set_max_proto_version(ctx, s->max_tls);
	SSL_CTX_use_certificate(ctx, s->id->cert);
	SSL_CTX_use_PrivateKey(ctx, s->id->key);
	if (s->chain)
		SSL_CTX_add1_chain_cert(ctx, s->chain->cert);
	SSL *ssl = SSL_new(ctx);
	SSL_set_fd(ssl, fd);
	int result;
	while ((result = SSL_accept(ssl)) != 1)
		if (SSL_get_error(ssl, result) != SSL_ERROR_WANT_READ || s->stop)
			break;
	if (result == 1) {
		s->handshakes++;
		while (s->secret_len < sizeof(s->secret)) {
			const int n = SSL_read(ssl, s->secret + s->secret_len,
			                       (int)(sizeof(s->secret) - s->secret_len));
			if (n > 0)
				s->secret_len += (size_t)n;
			else if (SSL_get_error(ssl, n) != SSL_ERROR_WANT_READ || s->stop)
				break;
		}
	}
	SSL_free(ssl);
	SSL_CTX_free(ctx);
	ERR_clear_error();
}

static void serve(server *s, int fd)
{
	const int on = 1;
	const struct timeval tick = { .tv_usec = 50000 };
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on)); // the client must cope alone
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tick, sizeof(tick));
	const ssize_t n = read_for(s, fd, s->request, sizeof(s->request));
	if (n <= 0)
		return;
	s->request_len = (size_t)n;
	uint8_t reply[19] = { 3, 0, 0, 19, 14, 0xD0, 0, 0, 0x12, 0x34, 0, 2, 0, 8, 0 };
	size_t reply_len = sizeof(reply);
	if (s->answer == ANSWER_NOTHING) {
		while (read_for(s, fd, s->raw, sizeof(s->raw)) > 0)
			;
		return;
	}
	if (s->answer == ANSWER_WITHOUT_CHOICE) {
		reply_len = reply[3] = 11;
		reply[4] = 6;
	} else if (s->answer == ANSWER_FAILURE) {
		reply[11] = 3;
		memcpy(reply + 15, &s->failure_code, 4);
	} else {
		const uint32_t choice = (uint32_t)s->answer;
		memcpy(reply + 15, &choice, 4);
	}
	send(fd, reply, reply_len, 0);
	if (s->answer > 0 && !s->silent_tls) {
		serve_tls(s, fd);
		return;
	}
	ssize_t got;
	while (s->raw_len < sizeof(s->raw) &&
	       (got = read_for(s, fd, s->raw + s->raw_len, sizeof(s->raw) - s->raw_len)) > 0)
		s->raw_len += (size_t)got;
}

static void *server_thread(void *argument)
{
	server *s = argument;
	while (!s->stop) {
		struct pollfd waiting = { .fd = s->listener, .events = POLLIN };
		if (poll(&waiting, 1, 50) <= 0) // accept() itself has no timeout on macOS
			continue;
		const int fd = accept(s->listener, NULL, NULL);
		if (fd < 0)
			continue;
		s->connections++;
		serve(s, fd);
		close(fd);
	}
	return NULL;
}

static void server_start(server *s)
{
	s->listener = socket(AF_INET, SOCK_STREAM, 0);
	struct sockaddr_in address = { .sin_family = AF_INET,
		                           .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	socklen_t len = sizeof(address);
	if (bind(s->listener, (struct sockaddr *)&address, len) != 0 || listen(s->listener, 4) != 0)
		abort();
	getsockname(s->listener, (struct sockaddr *)&address, &len);
	s->port = ntohs(address.sin_port);
	pthread_create(&s->thread, NULL, server_thread, s);
}

static void server_stop(server *s)
{
	s->stop = true;
	pthread_join(s->thread, NULL);
	close(s->listener);
}

// MARK: Client

enum { STOP_NEVER, STOP_IN_DECIDE };

typedef struct {
	// what to do
	int answer;
	double think; // seconds decide() takes
	int stop_when;
	bool free_in_decide;
	fairlead_rdp *rdp;
	// what happened
	atomic_int decided;
	uint8_t sha256[32];
	uint32_t flags;
	char host[128];
	uint16_t port;
	bool was_closed_before_decide;
	pthread_mutex_t lock;
	pthread_cond_t changed;
	int closed, after_closed;
	bool authenticating, connected;
	fairlead_rdp_error error;
	char message[256];
} client;

static int decide(void *ctx, const char *host, uint16_t port, const uint8_t *der, size_t der_len,
                  uint32_t flags)
{
	client *c = ctx;
	c->decided++;
	SHA256(der, der_len, c->sha256);
	c->flags = flags;
	c->port = port;
	snprintf(c->host, sizeof(c->host), "%s", host);
	if (c->think > 0)
		usleep((useconds_t)(c->think * 1e6));
	if (c->stop_when == STOP_IN_DECIDE)
		fairlead_rdp_disconnect(c->rdp);
	if (c->free_in_decide)
		fairlead_rdp_free(c->rdp);
	return c->answer;
}

static void state(void *ctx, fairlead_rdp_state state, fairlead_rdp_error error,
                  const char *message)
{
	client *c = ctx;
	pthread_mutex_lock(&c->lock);
	if (c->closed)
		c->after_closed++;
	if (state == FAIRLEAD_RDP_STATE_AUTHENTICATING)
		c->authenticating = true;
	if (state == FAIRLEAD_RDP_STATE_CONNECTED)
		c->connected = true;
	if (state == FAIRLEAD_RDP_STATE_CLOSED) {
		c->closed++;
		c->error = error;
		snprintf(c->message, sizeof(c->message), "%s", message);
		pthread_cond_signal(&c->changed);
	}
	pthread_mutex_unlock(&c->lock);
}

static const fairlead_rdp_callbacks CALLBACKS = { .decide = decide, .state = state };

static void client_start(client *c, uint16_t port, fairlead_rdp_options options, bool ask)
{
	pthread_mutex_init(&c->lock, NULL);
	pthread_cond_init(&c->changed, NULL);
	options.host = options.host ? options.host : "127.0.0.1";
	options.port = port;
	options.username = USER;
	fairlead_rdp_callbacks callbacks = CALLBACKS;
	if (!ask)
		callbacks.decide = NULL;
	c->rdp = fairlead_rdp_create(&options, &callbacks, c, NULL);
	if (!c->rdp)
		abort();
	char password[] = PASSWORD;
	CHECK(fairlead_rdp_connect(c->rdp, password, strlen(password)) == FAIRLEAD_RDP_OK);
	memset(password, 'x', sizeof(password)); // the wrapper must have its own copy
}

// Waits for STATE_CLOSED; false = still not closed after `limit` seconds
static bool client_wait(client *c, double limit)
{
	const struct timespec wait = { (time_t)limit, (long)((limit - (time_t)limit) * 1e9) };
	pthread_mutex_lock(&c->lock);
	while (!c->closed)
		if (pthread_cond_timedwait_relative_np(&c->changed, &c->lock, &wait) != 0)
			break;
	const bool closed = c->closed > 0;
	pthread_mutex_unlock(&c->lock);
	return closed;
}

static void client_finish(client *c)
{
	CHECK(client_wait(c, 10));
	fairlead_rdp_free(c->rdp);
	CHECK(c->closed == 1);
	CHECK(c->after_closed == 0);
	CHECK(!c->connected);
	CHECK(c->message[0] != 0);
	CHECK(!strstr(c->message, PASSWORD));
}

// One connection attempt from start to end. Gives the server a moment to read everything
// the client sent before looking at it.
static void attempt(server *s, client *c, fairlead_rdp_options options, bool ask, double linger)
{
	server_start(s);
	client_start(c, s->port, options, ask);
	if (linger > 0) {
		usleep((useconds_t)(linger * 1e6));
		fairlead_rdp_disconnect(c->rdp);
	}
	client_finish(c);
	usleep(100000);
	server_stop(s);
	// Never, in any test: credentials outside TLS.
	CHECK(!contains(s->request, s->request_len, USER));
	CHECK(!contains(s->request, s->request_len, PASSWORD));
	CHECK(!contains(s->raw, s->raw_len, USER));
	CHECK(!contains(s->raw, s->raw_len, PASSWORD));
}

#define TEST(name)                                                                          \
	current = name;                                                                         \
	printf("- %s\n", name);

// MARK: Tests

static void test_certificate_callback(void)
{
	TEST("a) refused certificate: decide() sees the real one, nothing is sent");
	{
		server s = { .answer = HYBRID, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_REFUSE };
		attempt(&s, &c, (fairlead_rdp_options){ 0 }, true, 0);
		CHECK(c.decided == 1);
		CHECK(memcmp(c.sha256, good.sha256, 32) == 0);
		CHECK(strcmp(c.host, "127.0.0.1") == 0);
		CHECK(c.port == s.port);
		CHECK(c.error == FAIRLEAD_RDP_ERROR_CERTIFICATE_REFUSED);
		CHECK(!c.authenticating);
		CHECK(s.handshakes == 1);
		CHECK(s.secret_len == 0); // no CredSSP byte
		CHECK(s.connections == 1);
	}
	TEST("a) accepted certificate: login starts, inside TLS only");
	{
		server s = { .answer = HYBRID, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE };
		attempt(&s, &c, (fairlead_rdp_options){ 0 }, true, 1.0);
		CHECK(c.decided == 1);
		CHECK(c.authenticating);
		CHECK(s.secret_len > 0 && s.secret[0] == 0x30); // a CredSSP TSRequest
		CHECK(contains(s.secret, s.secret_len, "NTLMSSP"));
		CHECK(!contains(s.secret, s.secret_len, PASSWORD));
	}
	TEST("a) with a chain, decide() gets the server's own certificate");
	{
		server s = { .answer = HYBRID, .id = &issued, .chain = &authority };
		client c = { .answer = FAIRLEAD_RDP_CERT_REFUSE };
		attempt(&s, &c, (fairlead_rdp_options){ 0 }, true, 0);
		CHECK(c.decided == 1);
		CHECK(memcmp(c.sha256, issued.sha256, 32) == 0);
		CHECK(!(c.flags & FAIRLEAD_RDP_CERT_FLAG_SELF_SIGNED));
	}
	TEST("b) no callback: refused");
	{
		server s = { .answer = HYBRID, .id = &good };
		client c = { 0 };
		attempt(&s, &c, (fairlead_rdp_options){ 0 }, false, 0);
		CHECK(c.error == FAIRLEAD_RDP_ERROR_CERTIFICATE_REFUSED);
		CHECK(s.secret_len == 0);
	}
	const int garbage[] = { 2, -1, 99, INT32_MIN, 257 };
	for (size_t i = 0; i < sizeof(garbage) / sizeof(garbage[0]); i++) {
		TEST("b) garbage answer: refused");
		server s = { .answer = HYBRID, .id = &good };
		client c = { .answer = garbage[i] };
		attempt(&s, &c, (fairlead_rdp_options){ 0 }, true, 0);
		CHECK(c.decided == 1);
		CHECK(c.error == FAIRLEAD_RDP_ERROR_CERTIFICATE_REFUSED);
		CHECK(s.secret_len == 0);
	}
}

static void test_nothing_is_remembered(void)
{
	TEST("c) every connection asks again, same or different certificate");
	const identity *certificates[] = { &good, &good, &other };
	for (int i = 0; i < 3; i++) {
		server s = { .answer = HYBRID, .id = certificates[i] };
		client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE };
		attempt(&s, &c, (fairlead_rdp_options){ 0 }, true, 0.5);
		CHECK(c.decided == 1);
		CHECK(memcmp(c.sha256, certificates[i]->sha256, 32) == 0);
	}
}

static void refused_before_certificate(int answer, uint32_t code, fairlead_rdp_options options)
{
	server s = { .answer = answer, .failure_code = code, .id = &good };
	client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE };
	attempt(&s, &c, options, true, 0);
	CHECK(c.decided == 0);
	CHECK(c.error == FAIRLEAD_RDP_ERROR_SECURITY_REFUSED);
	CHECK(s.raw_len == 0);
	CHECK(s.secret_len == 0);
}

static void test_security_layers(void)
{
	const fairlead_rdp_options strict = { 0 };
	const fairlead_rdp_options loose = { .allow_no_nla = true, .allow_tls10 = true };

	const int old[] = { TLS1_VERSION, TLS1_1_VERSION };
	for (int i = 0; i < 2; i++) {
		TEST("d) old TLS only: refused by default");
		{
			server s = { .answer = HYBRID, .id = &good, .max_tls = old[i] };
			client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE };
			attempt(&s, &c, strict, true, 0);
			CHECK(c.decided == 0);
			CHECK(c.error == FAIRLEAD_RDP_ERROR_TLS);
			CHECK(s.handshakes == 0);
		}
		TEST("d) old TLS only: reaches decide() with allow_tls10");
		{
			server s = { .answer = HYBRID, .id = &good, .max_tls = old[i] };
			client c = { .answer = FAIRLEAD_RDP_CERT_REFUSE };
			attempt(&s, &c, (fairlead_rdp_options){ .allow_tls10 = true }, true, 0);
			CHECK(c.decided == 1);
			CHECK(c.error == FAIRLEAD_RDP_ERROR_CERTIFICATE_REFUSED);
			CHECK(s.secret_len == 0);
		}
	}
	TEST("d) TLS 1.2 works by default");
	{
		server s = { .answer = HYBRID, .id = &good, .max_tls = TLS1_2_VERSION };
		client c = { .answer = FAIRLEAD_RDP_CERT_REFUSE };
		attempt(&s, &c, strict, true, 0);
		CHECK(c.decided == 1);
	}
	TEST("d) require_tls13: a server with only TLS 1.2 is refused, one with 1.3 is asked about");
	{
		server s = { .answer = HYBRID, .id = &good, .max_tls = TLS1_2_VERSION };
		client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE };
		attempt(&s, &c, (fairlead_rdp_options){ .require_tls13 = true }, true, 0);
		CHECK(c.decided == 0);
		CHECK(c.error == FAIRLEAD_RDP_ERROR_TLS);
		CHECK(s.handshakes == 0);
		CHECK(strstr(c.message, "TLS 1.3"));
	}
	{
		server s = { .answer = HYBRID, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_REFUSE };
		attempt(&s, &c, (fairlead_rdp_options){ .require_tls13 = true }, true, 0);
		CHECK(c.decided == 1);
		CHECK(s.handshakes == 1);
	}
	TEST("d) restricted_admin: a server that answers without it is refused");
	refused_before_certificate(HYBRID, 0, (fairlead_rdp_options){ .restricted_admin = true });
	TEST("d) RDP security without TLS: always refused");
	refused_before_certificate(RDP, 0, strict);
	refused_before_certificate(RDP, 0, loose);
	refused_before_certificate(ANSWER_WITHOUT_CHOICE, 0, strict);
	refused_before_certificate(ANSWER_WITHOUT_CHOICE, 0, loose);
	refused_before_certificate(ANSWER_FAILURE, 2, strict); // SSL_NOT_ALLOWED_BY_SERVER
	refused_before_certificate(ANSWER_FAILURE, 2, loose);
	TEST("d) protocols that were not offered: refused");
	refused_before_certificate(RDSTLS, 0, loose);
	refused_before_certificate(HYBRID_EX, 0, loose);
	refused_before_certificate(3, 0, loose);
	TEST("d) TLS without NLA: refused by default");
	refused_before_certificate(SSL_ONLY, 0, strict);
	refused_before_certificate(SSL_ONLY, 0, (fairlead_rdp_options){ .allow_tls10 = true });
	TEST("d) TLS without NLA: with allow_no_nla decide() still rules");
	{
		server s = { .answer = SSL_ONLY, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_REFUSE };
		attempt(&s, &c, (fairlead_rdp_options){ .allow_no_nla = true }, true, 0);
		CHECK(c.decided == 1);
		CHECK(c.error == FAIRLEAD_RDP_ERROR_CERTIFICATE_REFUSED);
		CHECK(s.secret_len == 0);
	}
	{
		server s = { .answer = SSL_ONLY, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE };
		attempt(&s, &c, (fairlead_rdp_options){ .allow_no_nla = true }, true, 0.5);
		CHECK(c.decided == 1);
		CHECK(s.secret_len > 0); // the RDP connection sequence goes on
	}
}

static uint32_t flags_for(const identity *id, const char *host)
{
	server s = { .answer = HYBRID, .id = id };
	client c = { .answer = FAIRLEAD_RDP_CERT_REFUSE };
	attempt(&s, &c, (fairlead_rdp_options){ .host = host }, true, 0);
	CHECK(c.decided == 1);
	return c.flags;
}

static void test_flags(void)
{
	TEST("e) wrong name, expired and not yet valid are reported");
	const uint32_t self = FAIRLEAD_RDP_CERT_FLAG_SELF_SIGNED;
	CHECK(flags_for(&good, "127.0.0.1") == self);
	CHECK(flags_for(&wrong_name, "127.0.0.1") == (self | FAIRLEAD_RDP_CERT_FLAG_HOST_MISMATCH));
	CHECK(flags_for(&good, "localhost") == (self | FAIRLEAD_RDP_CERT_FLAG_HOST_MISMATCH));
	CHECK(flags_for(&expired, "127.0.0.1") == (self | FAIRLEAD_RDP_CERT_FLAG_EXPIRED));
	CHECK(flags_for(&future, "127.0.0.1") == (self | FAIRLEAD_RDP_CERT_FLAG_NOT_YET_VALID));
}

static void test_failures(void)
{
	const fairlead_rdp_options quick = { .connect_timeout_ms = 1500 };
	TEST("f) closed port: readable error");
	{
		server s = { 0 };
		server_start(&s);
		server_stop(&s); // now nothing listens on s.port
		client c = { 0 };
		const double start = seconds();
		client_start(&c, s.port, (fairlead_rdp_options){ 0 }, true);
		client_finish(&c);
		CHECK(c.error == FAIRLEAD_RDP_ERROR_UNREACHABLE);
		CHECK(seconds() - start < 5);
	}
	for (int silent_tls = 0; silent_tls < 2; silent_tls++) {
		TEST("f) server hangs before or in TLS: timeout");
		server s = { .answer = silent_tls ? HYBRID : ANSWER_NOTHING, .silent_tls = true };
		client c = { 0 };
		const double start = seconds();
		attempt(&s, &c, quick, true, 0);
		CHECK(c.error == FAIRLEAD_RDP_ERROR_TIMEOUT);
		CHECK(seconds() - start >= 1.4 && seconds() - start < 4);

		TEST("f) disconnect while the server hangs");
		server s2 = { .answer = s.answer, .silent_tls = true };
		client c2 = { 0 };
		const double start2 = seconds();
		attempt(&s2, &c2, (fairlead_rdp_options){ 0 }, true, 0.3);
		CHECK(c2.error == FAIRLEAD_RDP_ERROR_CANCELLED);
		CHECK(seconds() - start2 < 3);
	}
	TEST("f) server hangs during login: timeout");
	{
		server s = { .answer = HYBRID, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE };
		attempt(&s, &c, quick, true, 0);
		CHECK(c.error == FAIRLEAD_RDP_ERROR_TIMEOUT);
		CHECK(s.secret_len > 0);
	}
	TEST("f) time spent in decide() does not count");
	{
		server s = { .answer = HYBRID, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE, .think = 2 };
		attempt(&s, &c, quick, true, 0);
		CHECK(c.authenticating);
		CHECK(s.secret_len > 0);
	}
	TEST("f) disconnect during decide(): a late yes sends nothing");
	{
		server s = { .answer = HYBRID, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE, .stop_when = STOP_IN_DECIDE };
		attempt(&s, &c, (fairlead_rdp_options){ 0 }, true, 0);
		CHECK(c.decided == 1);
		CHECK(c.error == FAIRLEAD_RDP_ERROR_CANCELLED);
		CHECK(!c.authenticating);
		CHECK(s.secret_len == 0);
	}
	TEST("f) free inside a callback");
	{
		server s = { .answer = HYBRID, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE, .free_in_decide = true };
		server_start(&s);
		client_start(&c, s.port, (fairlead_rdp_options){ 0 }, true);
		usleep(800000);
		CHECK(c.decided == 1);
		CHECK(c.closed == 0); // no callbacks after free
		server_stop(&s);
		CHECK(s.secret_len == 0);
	}
	TEST("f) disconnect or free at random moments");
	for (int i = 0; i < 30; i++) {
		server s = { .answer = HYBRID, .id = &good };
		client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE };
		server_start(&s);
		client_start(&c, s.port, (fairlead_rdp_options){ 0 }, true);
		usleep((useconds_t)(i * 1500));
		if (i % 2)
			fairlead_rdp_disconnect(c.rdp);
		const double start = seconds();
		fairlead_rdp_free(c.rdp);
		CHECK(seconds() - start < 2);
		CHECK(c.closed == 1);
		server_stop(&s);
	}
}

static void test_arguments(void)
{
	TEST("arguments: special host names of FreeRDP and nonsense are refused");
	const char *bad[] = { "", "/tmp/socket", "|3", "vsock://2", "-x", "a b", "a\nb", "[]" };
	for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
		fairlead_rdp_error error = FAIRLEAD_RDP_OK;
		const fairlead_rdp_options options = { .host = bad[i], .username = USER };
		CHECK(fairlead_rdp_create(&options, &CALLBACKS, NULL, &error) == NULL);
		CHECK(error == FAIRLEAD_RDP_ERROR_INVALID_ARGUMENT);
	}
	const fairlead_rdp_options options = { .host = "127.0.0.1", .username = USER, .port = 9 };
	fairlead_rdp *rdp = fairlead_rdp_create(&options, &CALLBACKS, NULL, NULL);
	CHECK(rdp != NULL);
	CHECK(fairlead_rdp_connect(rdp, "a\0b", 3) == FAIRLEAD_RDP_ERROR_INVALID_ARGUMENT);
	fairlead_rdp_mouse_move(rdp, 1, 1); // ignored, not connected
	fairlead_rdp_disconnect(rdp);
	fairlead_rdp_free(rdp); // never connected
	fairlead_rdp_free(NULL);
	CHECK(fairlead_rdp_scancode_for_mac_key(0x00) == 0x1E);  // A
	CHECK(fairlead_rdp_scancode_for_mac_key(0x7B) == 0x14B); // left arrow, extended

	TEST("arguments: an empty password ends as a login error, sending nothing");
	server s = { .answer = HYBRID, .id = &good };
	client c = { .answer = FAIRLEAD_RDP_CERT_ACCEPT_ONCE };
	pthread_mutex_init(&c.lock, NULL);
	pthread_cond_init(&c.changed, NULL);
	server_start(&s);
	const fairlead_rdp_options local = { .host = "127.0.0.1", .username = USER, .port = s.port };
	c.rdp = fairlead_rdp_create(&local, &CALLBACKS, &c, NULL);
	CHECK(fairlead_rdp_connect(c.rdp, NULL, 0) == FAIRLEAD_RDP_OK);
	CHECK(fairlead_rdp_connect(c.rdp, NULL, 0) == FAIRLEAD_RDP_ERROR_INVALID_ARGUMENT); // twice
	client_finish(&c);
	server_stop(&s);
	CHECK(c.error == FAIRLEAD_RDP_ERROR_LOGIN);
	CHECK(s.secret_len == 0);
}

// MARK: Environment and disk

static char home[1024];

static int count_files(const char *path)
{
	int count = 0;
	DIR *dir = opendir(path);
	if (!dir)
		return 0;
	struct dirent *entry;
	while ((entry = readdir(dir))) {
		if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0)
			continue;
		char child[2048];
		snprintf(child, sizeof(child), "%s/%s", path, entry->d_name);
		count += 1 + (entry->d_type == DT_DIR ? count_files(child) : 0);
	}
	closedir(dir);
	return count;
}

static void write_file(const char *name, const char *text)
{
	char path[2048];
	snprintf(path, sizeof(path), "%s/%s", home, name);
	FILE *file = fopen(path, "w");
	if (!file)
		abort();
	fputs(text, file);
	fclose(file);
}

static void make_folder(const char *name)
{
	char path[2048];
	snprintf(path, sizeof(path), "%s/%s", home, name);
	if (mkdir(path, 0700) != 0)
		abort();
}

// Everything FreeRDP and OpenSSL would like to read from the outside, set to something
// that would weaken or break the connection if it were used.
static void hostile_environment(void)
{
	const char *folder = getenv("RDP_TEST_HOME");
	if (!folder || count_files(folder) != 0) {
		printf("Run this through Scripts/test-rdp.sh\n");
		exit(2);
	}
	snprintf(home, sizeof(home), "%s", folder);
	make_folder(".config");
	make_folder(".config/freerdp");
	write_file(".config/freerdp/certificates.json", "{ \"ignore\": true }");
	write_file("openssl.cnf", "this is not a valid configuration [");

	char path[2048];
	setenv("HOME", home, 1);
	snprintf(path, sizeof(path), "%s/.config", home);
	setenv("XDG_CONFIG_HOME", path, 1);
	setenv("WLOG_LEVEL", "TRACE", 1);
	setenv("WLOG_FILTER", "com.freerdp:TRACE", 1);
	setenv("WLOG_APPENDER", "FILE", 1);
	setenv("WLOG_FILEAPPENDER_OUTPUT_FILE_PATH", home, 1);
	setenv("WLOG_FILEAPPENDER_OUTPUT_FILE_NAME", "leak.log", 1);
	setenv("https_proxy", "http://127.0.0.1:9", 1);
	setenv("HTTPS_PROXY", "http://127.0.0.1:9", 1);
	setenv("FREERDP_ASKPASS", "/usr/bin/false", 1);
	snprintf(path, sizeof(path), "%s/openssl.cnf", home);
	setenv("OPENSSL_CONF", path, 1);
	snprintf(path, sizeof(path), "%s/keys.log", home);
	setenv("SSLKEYLOGFILE", path, 1);
}

int main(void)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	hostile_environment();
	const int files_before = count_files(home);

	good = make_identity("127.0.0.1", -DAY, 30 * DAY, NULL);
	other = make_identity("127.0.0.1", -DAY, 30 * DAY, NULL);
	wrong_name = make_identity("other.example.test", -DAY, 30 * DAY, NULL);
	expired = make_identity("127.0.0.1", -30 * DAY, -DAY, NULL);
	future = make_identity("127.0.0.1", DAY, 30 * DAY, NULL);
	authority = make_identity("Fake Authority", -DAY, 30 * DAY, NULL);
	issued = make_identity("127.0.0.1", -DAY, 30 * DAY, &authority);

	test_arguments();
	test_certificate_callback();
	test_nothing_is_remembered();
	test_security_layers();
	test_flags();
	test_failures();

	TEST("c) nothing was written to the home folder");
	CHECK(count_files(home) == files_before);

	printf("%d checks, %d failed\n", checks, failures);
	return failures ? 1 : 0;
}
