// Files from the Mac to the server: the wrapper against fake_rdp_server.c. All content is made
// up by read_file() below; no file of this Mac is read.
#include "session_client.h"

#include <signal.h>
#include <sys/wait.h>

// MARK: The app's side

enum { MANY = 8 };
#define MB (1024ull * 1024)

static fairlead_rdp_file offered[MANY]; // what read_file() is allowed to be asked for
static size_t offered_count;
static pthread_mutex_t offered_lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_uint current_offer;       // 0 = none may be read
static atomic_int reads, reading, bad_reads, answers_yes, answers_no;
static atomic_uint last_answer;
static atomic_int hold;                 // read_file() waits while this is set
static atomic_int short_reads, fail_from; // fail at this offset; 0 = never
static atomic_int cut;                  // the file ends there instead
static atomic_int slow_us;

// Any 8 bytes of any file, from their position.
static uint64_t made_up(uint32_t file, uint64_t block)
{
	uint64_t x = (block + 1) * 0x9E3779B97F4A7C15ull ^ (uint64_t)(file + 1) << 56;
	x ^= x >> 29;
	return x * 0xBF58476D1CE4E5B9ull;
}

static void make_up(uint32_t file, uint64_t offset, uint8_t *to, size_t len)
{
	for (size_t i = 0; i < len;) {
		const uint64_t value = made_up(file, (offset + i) / 8);
		const size_t skip = (offset + i) % 8;
		const size_t part = len - i < 8 - skip ? len - i : 8 - skip;
		memcpy(to + i, (const uint8_t *)&value + skip, part);
		i += part;
	}
}

static int64_t read_file(void *ctx, uint32_t offer, uint32_t index, uint64_t offset,
                         uint8_t *buffer, uint32_t size)
{
	client *c = ctx;
	pthread_mutex_lock(&offered_lock);
	if (++reading > 1 || pthread_equal(c->thread, pthread_self()) ||
	    (current_offer != 0 && offer != current_offer) || index >= offered_count ||
	    offered[index].folder || offset >= offered[index].size || size == 0 || size > MB ||
	    size > offered[index].size - offset)
		bad_reads++;
	pthread_mutex_unlock(&offered_lock);
	reads++;
	while (hold)
		usleep(1000);
	if (slow_us)
		usleep((useconds_t)slow_us);
	int64_t got = size;
	if (fail_from && offset + size > (uint64_t)fail_from)
		got = cut ? 0 : -1;
	else if (short_reads && size > 1000)
		got = 1000 + size / 3;
	if (got > size)
		got = size;
	if (got > 0)
		make_up(index, offset, buffer, (size_t)got);
	reading--;
	return got;
}

static void files_offered(void *ctx, uint32_t offer, bool accepted)
{
	same_thread(ctx);
	last_answer = offer;
	if (accepted)
		answers_yes++;
	else
		answers_no++;
}

static fairlead_rdp *file_session(client *c)
{
	const int offers = server->offers;
	fairlead_rdp *rdp = session(c, (fairlead_rdp_options){ .share_clipboard = true });
	CHECK(wait_for(&server->offers, offers + 1));
	return rdp;
}

static uint32_t offer(fairlead_rdp *rdp, const fairlead_rdp_file *files, size_t count)
{
	const int yes = answers_yes;
	pthread_mutex_lock(&offered_lock);
	current_offer = 0;
	memcpy(offered, files, count * sizeof(*files));
	offered_count = count;
	pthread_mutex_unlock(&offered_lock);
	const uint32_t number = fairlead_rdp_offer_files(rdp, files, count);
	current_offer = number;
	CHECK(number != 0);
	CHECK(wait_for(&answers_yes, yes + 1));
	CHECK(last_answer == number);
	return number;
}

static void settle(void)
{
	usleep(150000);
}

// MARK: The server's side

enum { SIZE = 1, RANGE = 2 };

// Asks for a part and waits. True if it was answered with data.
static bool ask_with_lock(uint32_t index, uint32_t flags, uint64_t offset, uint32_t len,
                          const uint32_t *lock)
{
	static uint32_t stream = 0x70000000;
	const int before = server->file_answers;
	const uint32_t request[] = { ++stream, index, flags, (uint32_t)offset,
		                         (uint32_t)(offset >> 32), len, lock ? *lock : 0 };
	memcpy(server->file_ask, request, sizeof(request));
	server->file_ask_len = lock ? 28 : 24;
	server->ask_file = 1;
	CHECK(wait_for(&server->file_answers, before + 1));
	CHECK(server->file_answer_stream == (int)stream);
	CHECK(!server->file_failed || server->file_answer_len == 0);
	return !server->file_failed;
}

static bool ask(uint32_t index, uint32_t flags, uint64_t offset, uint32_t len)
{
	return ask_with_lock(index, flags, offset, len, NULL);
}

static void send_lock(uint16_t type, uint32_t id)
{
	const uint16_t header[] = { type, 0, 4, 0 };
	memcpy(server->raw, header, 8);
	memcpy(server->raw + 8, &id, 4);
	server->raw_len = 12;
	server->send_raw = 1;
	CHECK(wait_zero(&server->send_raw));
}

static bool ask_format(int format)
{
	const int before = server->answers;
	server->ask_format = format;
	CHECK(wait_for(&server->answers, before + 1));
	return !server->answer_failed;
}

static void server_copies(const char *text)
{
	const int before = server->text_requests;
	uint32_t len = 0;
	for (; *text; text++) {
		server->text[len++] = (uint8_t)*text;
		server->text[len++] = 0;
	}
	server->text_len = len;
	server->offer = 1;
	CHECK(wait_for(&server->text_requests, before + 1));
}

static void start_paste(void)
{
	server->pasted = server->pasted_bad = 0;
	server->paste = 1;
	CHECK(wait_zero(&server->paste));
}

static bool paste(void)
{
	const int before = server->pastes;
	start_paste();
	return wait_for(&server->pastes, before + 1);
}

static bool same_content(const fake_pasted_file *file, uint32_t index)
{
	uint8_t *content = malloc(file->bytes + 1), hash[32];
	make_up(index, 0, content, file->bytes);
	SHA256(content, file->bytes, hash);
	free(content);
	return memcmp(hash, file->sha256, 32) == 0;
}

// MARK: Tests

static void test_paste(void)
{
	printf("- files, folders and names arrive as they are\n");
	const fairlead_rdp_file files[] = {
		{ "empty.txt", false, 0, 1766500000 },
		{ "one byte", false, 1, 0 },
		{ "folder", true, 0, 1766500001 },
		{ "folder/Gr\xC3\xBC\xC3\x9F" "e \xE6\x97\xA5\xE6\x9C\xAC \xF0\x9F\x98\x80.txt", false, 65537, -5 },
		{ "folder/inner", true, 0, 0 },
		{ "folder/inner/big.bin", false, 9 * MB + 123, INT64_MAX },
		{ "last", false, 256 * 1024, 1 },
	};
	enum { COUNT = sizeof(files) / sizeof(files[0]) };
	client c = { 0 };
	fairlead_rdp *rdp = file_session(&c);
	CHECK(server->client_clip_flags == 0x3E); // all, with locks and huge files
	const uint32_t number = offer(rdp, files, COUNT);
	CHECK(server->offered_files && !server->offered_text);
	CHECK(reads == 0); // nothing is read before the server asks
	const int parts[] = { 0, 65536, 1000, 4 * 1024 * 1024 };
	for (int round = 0; round < 4; round++) {
		server->paste_part = parts[round];
		short_reads = round == 1;
		CHECK(paste());
		CHECK(server->pasted == COUNT && server->pasted_bad == 0);
		for (uint32_t i = 0; i < COUNT; i++) {
			const fake_pasted_file *got = &server->pasted_files[i];
			char path[1024];
			snprintf(path, sizeof(path), "%s", files[i].name);
			for (char *p = path; *p; p++)
				*p = *p == '/' ? '\\' : *p;
			CHECK(strcmp(got->path, path) == 0);
			CHECK(got->size == files[i].size && got->bytes == files[i].size);
			CHECK(got->flags == 0x4064); // attributes, write time, size, progress window
			CHECK(got->attributes == (files[i].folder ? 0x10 : 0x80));
			CHECK(files[i].folder || same_content(got, i));
		}
	}
	short_reads = 0;
	server->paste_part = 0;
	CHECK(server->pasted_files[0].modified == (1766500000ull + 11644473600) * 10000000);
	CHECK(server->pasted_files[1].modified == 11644473600ull * 10000000);
	CHECK(server->pasted_files[3].modified == (11644473600ull - 5) * 10000000);
	CHECK(server->pasted_files[5].modified == (253402300799ull + 11644473600) * 10000000);

	printf("- Ctrl+V pastes\n");
	const int pastes = server->pastes;
	fairlead_rdp_key(rdp, 0x1D, true, false);
	fairlead_rdp_key(rdp, 0x2F, true, false);
	fairlead_rdp_key(rdp, 0x2F, false, false);
	fairlead_rdp_key(rdp, 0x1D, false, false);
	CHECK(wait_for(&server->pastes, pastes + 1));

	printf("- a file of 5 GB\n");
	const uint64_t huge = 5 * 1024 * MB;
	const uint32_t part = 1 << 20;
	const uint32_t second = offer(rdp, &(fairlead_rdp_file){ "huge.iso", false, huge, 0 }, 1);
	CHECK(second != number);
	server->paste_sample = 1;
	server->paste_part = (int)part;
	CHECK(paste());
	const uint64_t offsets[] = { 0, 0xFFFFFFFFull - part / 2, huge - part };
	uint8_t *content = malloc(3 * part), hash[32];
	for (int i = 0; i < 3; i++)
		make_up(0, offsets[i], content + i * part, part);
	SHA256(content, 3 * part, hash);
	free(content);
	CHECK(server->pasted == 1 && server->pasted_bad == 0);
	CHECK(server->pasted_files[0].size == huge);
	CHECK(memcmp(hash, server->pasted_files[0].sha256, 32) == 0);
	server->paste_sample = server->paste_part = 0;

	printf("- a file that cannot be read, or got shorter, fails alone\n");
	const fairlead_rdp_file two[] = { { "a", false, 2 * MB, 0 }, { "b", false, 5000, 0 } };
	offer(rdp, two, 2);
	fail_from = 1024 * 1024;
	for (cut = 0; cut < 2; cut++) {
		CHECK(paste());
		CHECK(server->pasted == 2 && server->pasted_bad == 1);
		CHECK(!server->pasted_files[0].good && server->pasted_files[1].good);
	}
	fail_from = 0;

	printf("- the picture goes on while a disk is slow\n");
	hold = 1;
	const int before = server->pastes;
	start_paste();
	CHECK(wait_for(&reading, 1));
	const int frames = c.frames;
	server->draw = 1;
	CHECK(wait_for(&c.frames, frames + 1));
	hold = 0;
	CHECK(wait_for(&server->pastes, before + 1));
	CHECK(server->pasted_bad == 0);

	printf("- 10000 files\n");
	static fairlead_rdp_file many[FAIRLEAD_RDP_MAX_FILES + 1];
	static char names[FAIRLEAD_RDP_MAX_FILES + 1][16];
	for (int i = 0; i <= FAIRLEAD_RDP_MAX_FILES; i++) {
		snprintf(names[i], sizeof(names[i]), "%d", i);
		many[i] = (fairlead_rdp_file){ .name = names[i] };
	}
	CHECK(fairlead_rdp_offer_files(rdp, many, FAIRLEAD_RDP_MAX_FILES + 1) == 0);
	const double start = seconds();
	const int yes = answers_yes;
	CHECK(fairlead_rdp_offer_files(rdp, many, FAIRLEAD_RDP_MAX_FILES) != 0);
	CHECK(wait_for(&answers_yes, yes + 1));
	CHECK(paste());
	CHECK(server->pasted == FAIRLEAD_RDP_MAX_FILES && server->pasted_bad == 0);
	printf("  took %.1f s\n", seconds() - start);
	CHECK(!c.closed);
	finish(&c, rdp);
	CHECK(server->mixed_up_answers == 0 && server->bad_file_lists == 0);
}

static void test_lists(void)
{
	printf("- lists that are refused\n");
	client c = { 0 };
	fairlead_rdp *rdp = file_session(&c);
	char longest[261], too_long[262], long_part[300];
	memset(longest, 'x', sizeof(longest));
	longest[129] = '/';
	longest[259] = 0;
	memcpy(too_long, longest, 259);
	too_long[259] = 'x';
	too_long[260] = 0;
	memset(long_part, 'y', 256);
	long_part[256] = 0;
	char top[130];
	memcpy(top, longest, 129);
	top[129] = 0;
	const char *const bad[] = { NULL, "", "/", "/a", "//a", "a/", "a//b", ".", "..", "../a", "a/../b",
		                        "a/./b", "C:", "C:/a", "C:a", "\\a", "a\\b", "..\\a", "a:b", "a*",
		                        "a?", "a\"", "a<", "a>", "a|b", "a\nb", "a\x01", "a.", "a ", "a /b",
		                        "nul", "NUL.txt", "Con", "aux.tar.gz", "com1", "LPT9.x", "prn ",
		                        "COM\xC2\xB9", "nul .txt", "conin$", "\xFF", "a\xC3", "\xC0\xAF",
		                        "\xED\xA0\x80", "\xF5\x80\x80\x80", "\xE0\x80\xAF", long_part,
		                        "missing/a" };
	for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
		const fairlead_rdp_file files[] = { { "good", false, 1, 0 }, { bad[i], false, 1, 0 } };
		if (fairlead_rdp_offer_files(rdp, files, 2) != 0) {
			printf("  taken: %s\n", bad[i] ? bad[i] : "NULL");
			CHECK(false);
		}
	}
	const fairlead_rdp_file sets[][3] = {
		{ { "a", false, 1, 0 }, { "b", false, 1, 0 }, { "a", false, 1, 0 } },
		{ { "a", false, 1, 0 }, { "b", false, 1, 0 }, { "A", false, 1, 0 } },
		{ { "\xC3\xA4", false, 1, 0 }, { "b", false, 1, 0 }, { "\xC3\x84", false, 1, 0 } },
		{ { "a", false, 1, 0 }, { "a/b", false, 1, 0 }, { "c", false, 1, 0 } }, // in a file
		{ { "a/b", false, 1, 0 }, { "a", true, 0, 0 }, { "c", false, 1, 0 } },  // folder later
		{ { "a", true, 0, 0 }, { "a/b/c", false, 1, 0 }, { "c", false, 1, 0 } },
		{ { top, true, 0, 0 }, { too_long, false, 1, 0 }, { "c", false, 1, 0 } },
		{ { "a", false, UINT64_MAX, 0 }, { "b", false, 1, 0 }, { "c", false, 1, 0 } },
	};
	for (size_t i = 0; i < sizeof(sets) / sizeof(sets[0]); i++)
		CHECK(fairlead_rdp_offer_files(rdp, sets[i], 3) == 0);
	CHECK(fairlead_rdp_offer_files(rdp, sets[0], 0) == 0);
	CHECK(fairlead_rdp_offer_files(rdp, NULL, 1) == 0);
	CHECK(fairlead_rdp_offer_files(NULL, sets[0], 1) == 0);
	fairlead_rdp_withdraw_files(NULL);

	printf("- unusual names that are fine\n");
	const fairlead_rdp_file good[] = { { top, true, 0, 0 }, { longest, false, 3, 0 },
		                               { " .hidden", false, 1, 0 }, { "com0", false, 1, 0 },
		                               { "nullable", false, 1, 0 }, { "a..b", false, 1, 0 },
		                               { "COM10", false, 1, 0 }, { "con-x.txt", false, 1, 0 } };
	offer(rdp, good, sizeof(good) / sizeof(good[0]));
	CHECK(paste() && server->pasted == 8 && server->pasted_bad == 0);
	CHECK(strlen(server->pasted_files[1].path) == 259);
	finish(&c, rdp);

	printf("- not without the clipboard, a connection or a server that can\n");
	client c2 = { 0 };
	rdp = session(&c2, (fairlead_rdp_options){ 0 });
	CHECK(fairlead_rdp_offer_files(rdp, good, 1) == 0);
	finish(&c2, rdp);
	const struct {
		int flags;
		bool files, huge;
	} servers[] = { { 0x02, false, false }, { 0x3C, false, false }, { 0x1E, true, false },
		            { 0x26, true, true } };
	const fairlead_rdp_file sized[] = { { "a", false, UINT32_MAX, 0 }, { "b", false, 1ull << 32, 0 } };
	for (size_t i = 0; i < sizeof(servers) / sizeof(servers[0]); i++) {
		client c3 = { 0 };
		server->clip_flags = servers[i].flags;
		rdp = file_session(&c3);
		current_offer = 0;
		CHECK((fairlead_rdp_offer_files(rdp, sized, 1) != 0) == servers[i].files);
		CHECK((fairlead_rdp_offer_files(rdp, sized, 2) != 0) == servers[i].huge);
		fairlead_rdp_disconnect(rdp);
		CHECK(fairlead_rdp_offer_files(rdp, sized, 1) == 0);
		CHECK(wait_for(&c3.closed, 1));
		CHECK(fairlead_rdp_offer_files(rdp, sized, 1) == 0);
		finish(&c3, rdp);
	}
	server->clip_flags = 0;

	printf("- a server that refuses the offer, or never answers\n");
	client c4 = { 0 };
	rdp = file_session(&c4);
	server->refuse_lists = 1;
	const int no = answers_no;
	const uint32_t refused = fairlead_rdp_offer_files(rdp, good, 1);
	CHECK(refused != 0 && wait_for(&answers_no, no + 1) && last_answer == refused);
	server->refuse_lists = 0;
	CHECK(!ask(0, SIZE, 0, 8));
	server->hold_lists = 1;
	const int yes = answers_yes, lists = server->offers;
	CHECK(fairlead_rdp_offer_files(rdp, good, 1) != 0);
	CHECK(wait_for(&server->offers, lists + 1));
	CHECK(!ask(0, SIZE, 0, 8)); // not accepted yet
	CHECK(answers_yes == yes);
	server->hold_lists = 0;
	finish(&c4, rdp);
}

static void test_hostile(void)
{
	printf("- a hostile server reads nothing but the files, inside their size\n");
	const fairlead_rdp_file files[] = { { "folder", true, 0, 0 },
		                                { "folder/a", false, 20 * MB, 0 },
		                                { "b", false, 10, 0 } };
	client c = { 0 };
	fairlead_rdp *rdp = file_session(&c);
	offer(rdp, files, 3);
	const int before = reads;
	const struct {
		uint32_t index, flags;
		uint64_t offset;
		uint32_t len;
	} bad[] = {
		{ 3, RANGE, 0, 10 }, { 3, SIZE, 0, 8 }, { UINT32_MAX, RANGE, 0, 10 },
		{ 0x80000001, RANGE, 0, 10 }, { 0, RANGE, 0, 10 }, { 0, SIZE, 0, 8 },
		{ 2, 0, 0, 8 }, { 2, SIZE | RANGE, 0, 8 }, { 2, 4, 0, 8 }, { 2, RANGE | 0x80000000, 0, 8 },
		{ 2, RANGE, 11, 1 }, { 2, RANGE, UINT64_MAX, 10 }, { 2, RANGE, UINT64_MAX - 3, 8 },
		{ 2, RANGE, 1ull << 63, 10 }, { 2, RANGE, 1ull << 32, 10 },
		{ 1, RANGE, 0, 8 * MB + 1 }, { 1, RANGE, 0, UINT32_MAX },
	};
	for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++)
		CHECK(!ask(bad[i].index, bad[i].flags, bad[i].offset, bad[i].len));
	CHECK(reads == before);

	CHECK(ask(2, SIZE, 0, 8) && server->file_answer_len == 8 && server->answer[0] == 10);
	CHECK(ask(2, RANGE, 10, 100) && server->file_answer_len == 0); // the end
	CHECK(ask(2, RANGE, 5, 0) && server->file_answer_len == 0);
	CHECK(reads == before);
	uint8_t expected[10];
	make_up(2, 0, expected, 10);
	CHECK(ask(2, RANGE, 4, UINT32_MAX) && server->file_answer_len == 6);
	CHECK(memcmp(server->answer, expected + 4, 6) == 0);
	CHECK(ask(1, RANGE, 12 * MB, 8 * MB) && server->file_answer_len == 8 * MB);

	printf("- locks do not keep an old offer alive\n");
	const uint32_t first_lock = 77, second_lock = 78, unknown = 79;
	send_lock(10, first_lock);
	CHECK(ask_with_lock(2, SIZE, 0, 8, &first_lock));
	CHECK(!ask_with_lock(2, SIZE, 0, 8, &unknown));
	const fairlead_rdp_file other[] = { { "x", false, 7, 0 }, { "y", false, 7, 0 }, { "z", false, 7, 0 } };
	offer(rdp, other, 3);
	const int reads_before = reads;
	CHECK(!ask_with_lock(2, SIZE, 0, 8, &first_lock));
	CHECK(!ask_with_lock(2, RANGE, 0, 7, &first_lock));
	CHECK(reads == reads_before);
	send_lock(10, second_lock);
	CHECK(ask_with_lock(2, RANGE, 0, 7, &second_lock));
	send_lock(11, second_lock);
	CHECK(!ask_with_lock(2, RANGE, 0, 7, &second_lock));
	for (uint32_t i = 1000; i < 1100; i++)
		send_lock(10, i);
	const uint32_t oldest = 1000, newest = 1099;
	CHECK(!ask_with_lock(0, SIZE, 0, 8, &oldest) && ask_with_lock(0, SIZE, 0, 8, &newest));

	printf("- nothing after a withdrawal, new text or a copy on the server\n");
	const uint16_t text[] = { 'h', 'i' };
	for (int i = 0; i < 4; i++) {
		offer(rdp, files, 3);
		CHECK(ask(2, RANGE, 0, 10));
		CHECK(!ask_format(13));
		const int lists = server->offers, asked = reads;
		if (i == 0) {
			fairlead_rdp_withdraw_files(rdp);
		} else if (i == 1) {
			CHECK(fairlead_rdp_set_clipboard(rdp, text, 2));
		} else if (i == 2) {
			server_copies("from the server");
		} else { // files on the server, which FreeRDP hides from us
			const uint8_t list[] = { 2, 0, 0, 0, 46, 0, 0, 0, 9, 0xC0, 0, 0, 'F', 0, 'i', 0, 'l', 0,
				                     'e', 0, 'G', 0, 'r', 0, 'o', 0, 'u', 0, 'p', 0, 'D', 0, 'e', 0,
				                     's', 0, 'c', 0, 'r', 0, 'i', 0, 'p', 0, 't', 0, 'o', 0, 'r', 0,
				                     'W', 0, 0, 0 };
			memcpy(server->raw, list, sizeof(list));
			server->raw_len = sizeof(list);
			server->send_raw = 1;
			CHECK(wait_zero(&server->send_raw));
		}
		if (i < 2) {
			CHECK(wait_for(&server->offers, lists + 1));
			CHECK(!server->offered_files && server->offered_text == (i == 1));
			CHECK(ask_format(13) == (i == 1));
		}
		settle();
		CHECK(!ask(2, SIZE, 0, 8) && !ask(2, RANGE, 0, 10));
		CHECK(!ask_format(0xC0F1) && !ask_format(0xC0F2));
		CHECK(reads == asked);
	}

	printf("- the server's clipboard starts again: nothing is on offer any more\n");
	offer(rdp, files, 3);
	const uint8_t ready[8] = { 1 };
	memcpy(server->raw, ready, sizeof(ready));
	server->raw_len = sizeof(ready);
	const int lists = server->offers;
	server->send_raw = 1;
	CHECK(wait_for(&server->offers, lists + 1));
	CHECK(!server->offered_files && !ask(2, SIZE, 0, 8));
	offer(rdp, files, 3);
	CHECK(ask(2, RANGE, 0, 10));

	printf("- answers to lists that were never sent mean nothing\n");
	const uint8_t yes_list[8] = { 3, 0, 1 };
	for (int i = 0; i < 5; i++) {
		memcpy(server->raw, yes_list, sizeof(yes_list));
		server->raw_len = sizeof(yes_list);
		server->send_raw = 1;
		CHECK(wait_zero(&server->send_raw));
	}
	settle();
	server->hold_lists = 1;
	const int yes = answers_yes;
	CHECK(fairlead_rdp_offer_files(rdp, files, 3) != 0);
	settle();
	CHECK(answers_yes == yes);
	server->hold_lists = 0;
	CHECK(!c.closed);
	finish(&c, rdp);

	printf("- floods of requests\n");
	for (int i = 0; i < 3; i++) {
		client c2 = { 0 };
		rdp = file_session(&c2);
		offer(rdp, files, 3);
		const int asked = reads, answered = server->file_answers;
		hold = i == 0; // a slow disk: the queue must not grow without end
		if (i < 2) {
			const uint32_t request[] = { 5, 1, RANGE, 0, 0, i == 0 ? 8 * MB : 100, 0 };
			memcpy(server->file_ask, request, sizeof(request));
			server->file_ask_len = 24;
			server->ask_file = i == 0 ? 5000 : 200;
		} else {
			const int answers = server->answers; // of 2 KB each
			server->ask_times = 5000;
			server->ask_format = 0xC0F1;
			CHECK(wait_zero(&server->ask_format));
			for (int j = 0; j < 2000 && !c2.closed && server->answers < answers + 5000; j++)
				usleep(5000);
			CHECK(c2.closed || server->answers == answers + 5000);
			server->ask_times = 0;
		}
		if (i == 0) {
			settle();
			CHECK(reads - asked <= 1);
			hold = 0;
			CHECK(wait_for(&c2.closed, 1));
		} else if (i == 1) { // many at a time, but no more than there is room for
			CHECK(wait_for(&server->file_answers, answered + 200));
			CHECK(!server->file_failed && !c2.closed);
		}
		finish(&c2, rdp);
		server->ask_file = 0;
		server->ask_format = 0;
	}

	printf("- 300 random requests\n");
	client c3 = { 0 };
	rdp = file_session(&c3);
	offer(rdp, files, 3);
	srandom(4711);
	for (int i = 0; i < 300; i++) {
		const uint64_t offsets[] = { 0, 5, 10, 11, 20 * MB, 20 * MB - 1, UINT64_MAX, (uint64_t)random() };
		const uint32_t lens[] = { 0, 1, 8, 4096, MB, 9 * MB, UINT32_MAX, (uint32_t)random() };
		const uint32_t index = (uint32_t)random() % 4, len = lens[random() % 8];
		const uint64_t offset = offsets[random() % 8];
		const uint64_t size = index < 3 ? files[index].size : 0;
		const uint64_t want = offset > size ? 0 : size - offset < len ? size - offset : len;
		const bool good = index > 0 && index < 3 && offset <= size && want <= 8 * MB;
		CHECK(ask(index, RANGE, offset, len) == good);
		CHECK(server->file_answer_len == (good ? (int)want : 0));
	}
	CHECK(!c3.closed);
	finish(&c3, rdp);
}

static void *let_go(void *unused)
{
	usleep(400000);
	hold = 0;
	return unused;
}

static void test_ends_while_reading(void)
{
	printf("- withdraw, replace, disconnect, a lost connection and free while a file is read\n");
	const fairlead_rdp_file big = { "big", false, 64 * MB, 0 }, small = { "small", false, 100, 0 };
	for (int i = 0; i < 5; i++) {
		client c = { 0 };
		fairlead_rdp *rdp = file_session(&c);
		offer(rdp, &big, 1);
		const int pastes = server->pastes;
		hold = 1;
		start_paste();
		CHECK(wait_for(&reading, 1));
		const int asked = reads;
		if (i == 0 || i == 1) {
			const double start = seconds();
			if (i == 0)
				fairlead_rdp_withdraw_files(rdp);
			else
				offer(rdp, &small, 1);
			CHECK(seconds() - start < 1); // does not wait for the disk
			hold = 0;
			CHECK(wait_for(&server->pastes, pastes + 1));
			CHECK(server->pasted == 1 && server->pasted_bad == 1);
			CHECK(reads == asked); // not one more
			if (i == 1)
				CHECK(paste() && server->pasted_bad == 0);
		} else if (i == 2 || i == 3) {
			if (i == 2)
				fairlead_rdp_disconnect(rdp);
			else
				server->end = FAKE_END_RESET;
			const double start = seconds();
			CHECK(wait_for(&c.closed, 1));
			CHECK(seconds() - start < 1); // does not wait for the disk
			CHECK(c.error == (i == 2 ? FAIRLEAD_RDP_ERROR_CANCELLED
			                         : FAIRLEAD_RDP_ERROR_CONNECTION_LOST));
			CHECK(reading == 1);
			CHECK(fairlead_rdp_offer_files(rdp, &small, 1) == 0);
			pthread_t helper;
			pthread_create(&helper, NULL, let_go, NULL);
			const double freeing = seconds();
			finish(&c, rdp); // but this does
			CHECK(seconds() - freeing > 0.3);
			CHECK(reading == 0 && reads == asked);
			pthread_join(helper, NULL);
			continue;
		} else {
			hold = 0;
			slow_us = 100000;
			settle();
		}
		const int disconnected = server->disconnected;
		finish(&c, rdp);
		CHECK(reading == 0);
		if (i == 4)
			CHECK(wait_for(&server->disconnected, disconnected + 1));
		slow_us = 0;
		const int after = reads;
		settle();
		CHECK(reads == after);
	}

	printf("- offers, withdrawals and pastes all at once\n");
	client c = { 0 };
	fairlead_rdp *rdp = file_session(&c);
	const fairlead_rdp_file files[] = { { "a", false, 3 * MB, 0 }, { "b", false, 100, 0 } };
	memcpy(offered, files, sizeof(files));
	offered_count = 2;
	current_offer = 0; // changes too quickly to check
	const uint16_t text[] = { 't' };
	for (int i = 0; i < 400; i++) {
		if (i % 7 == 3)
			fairlead_rdp_withdraw_files(rdp);
		else if (i % 7 == 5)
			fairlead_rdp_set_clipboard(rdp, text, 1);
		else
			CHECK(fairlead_rdp_offer_files(rdp, files, 2) != 0);
		if (i % 3 == 0)
			server->paste = 1;
		usleep((useconds_t)(random() % 4000));
	}
	CHECK(!c.closed);
	finish(&c, rdp);
}

static fairlead_rdp *_Atomic to_free;

static void free_in_callback(void *ctx, uint32_t number, bool accepted)
{
	files_offered(ctx, number, accepted);
	while (!to_free)
		usleep(1000);
	fairlead_rdp_free(to_free);
	((client *)ctx)->closed = 1; // from here on read_file() would count as bad
}

static void test_free_in_callback(void)
{
	printf("- free inside files_offered()\n");
	client c = { 0 };
	session_files_offered = free_in_callback;
	fairlead_rdp *rdp = file_session(&c);
	const int gone = server->disconnected;
	const fairlead_rdp_file file = { "a", false, 100, 0 };
	CHECK(fairlead_rdp_offer_files(rdp, &file, 1) != 0);
	to_free = rdp;
	CHECK(wait_for(&c.closed, 1));
	CHECK(wait_for(&server->disconnected, gone + 1));
	settle();
	session_files_offered = files_offered;
}

int main(void)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	const char *home = getenv("RDP_TEST_HOME");
	if (!home) {
		printf("Run this through Scripts/test-rdp.sh\n");
		return 2;
	}
	const pid_t child = start_server(home);
	if (child < 0)
		return 2;
	session_files_offered = files_offered;
	session_read_file = read_file;

	test_paste();
	test_lists();
	test_hostile();
	test_ends_while_reading();
	test_free_in_callback();
	CHECK(bad_reads == 0);
	CHECK(server->mixed_up_answers == 0);

	int status = 0;
	CHECK(waitpid(child, &status, WNOHANG) == 0); // the server must have survived
	kill(child, SIGKILL);
	waitpid(child, &status, 0);
	printf("%d checks, %d failed\n", checks, failures);
	return failures ? 1 : 0;
}
