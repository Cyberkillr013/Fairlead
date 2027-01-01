// The part of fake_rdp_server.c that pastes files the client offers, the way Windows does:
// ask for the list, then for sizes and parts, several requests at a time. Nothing is written
// to disk; the parts are only hashed. Included once, in the clipboard section.
#ifndef FAKE_FILE_PASTE_H
#define FAKE_FILE_PASTE_H

enum { FILE_SIZE = 1, FILE_RANGE = 2, DESCRIPTOR = 592, IN_FLIGHT = 6, SAMPLES = 3 };
enum { CLIP_LONG_NAMES = 2, CLIP_STREAMS = 4, CLIP_NO_PATHS = 8, CLIP_LOCKS = 16, CLIP_HUGE = 32 };

static struct {
	bool running, wants_list;
	uint32_t format;    // of the offered list, 0 = no files on offer
	uint32_t lock, stream;
	uint8_t *list;
	uint32_t count;
	uint32_t ask_file, ask_step; // what to ask for next
	uint32_t done;               // files that are finished
	bool failed;                 // the file `done`
	uint64_t bytes;
	EVP_MD_CTX *hash;
	struct {
		uint32_t stream, file, flags, len;
	} open[IN_FLIGHT];
	int open_count;
} paste;

static uint64_t described_size(uint32_t file)
{
	const uint8_t *at = paste.list + 4 + (size_t)file * DESCRIPTOR;
	return (uint64_t)read32(at + 64) << 32 | read32(at + 68);
}

static bool described_folder(uint32_t file)
{
	return read32(paste.list + 4 + (size_t)file * DESCRIPTOR + 36) & 0x10;
}

static void described_path(uint32_t file, char *path, size_t size)
{
	const uint8_t *name = paste.list + 4 + (size_t)file * DESCRIPTOR + 72;
	size_t out = 0;
	for (int i = 0; i < 260 && out + 5 < size; i++) {
		uint32_t code = name[i * 2] | (uint32_t)name[i * 2 + 1] << 8;
		if (code == 0)
			break;
		if (code >> 10 == 0x36 && i < 259) {
			i++;
			code = 0x10000 + ((code & 0x3FF) << 10) +
			       ((name[i * 2] | (uint32_t)name[i * 2 + 1] << 8) & 0x3FF);
		}
		if (code < 0x80) {
			path[out++] = (char)code;
		} else if (code < 0x800) {
			path[out++] = (char)(0xC0 | code >> 6);
			path[out++] = (char)(0x80 | (code & 0x3F));
		} else {
			if (code < 0x10000) {
				path[out++] = (char)(0xE0 | code >> 12);
			} else {
				path[out++] = (char)(0xF0 | code >> 18);
				path[out++] = (char)(0x80 | (code >> 12 & 0x3F));
			}
			path[out++] = (char)(0x80 | (code >> 6 & 0x3F));
			path[out++] = (char)(0x80 | (code & 0x3F));
		}
	}
	path[out] = 0;
}

static void paste_reset(void)
{
	free(paste.list);
	EVP_MD_CTX_free(paste.hash);
	memset(&paste, 0, sizeof(paste));
}

static void paste_start(freerdp_peer *peer)
{
	const uint32_t format = paste.format;
	if (paste.running)
		return;
	paste.running = paste.wants_list = true;
	if (S->clip_flags & CLIP_LOCKS) {
		static uint32_t last_lock;
		paste.lock = ++last_lock;
		clipboard_send(peer, LOCK, 0, &paste.lock, 4);
	}
	clipboard_send(peer, ASK, 0, &format, 4);
}

static void paste_end(freerdp_peer *peer)
{
	const uint32_t format = paste.format, lock = paste.lock;
	if (lock != 0)
		clipboard_send(peer, UNLOCK, 0, &lock, 4);
	paste_reset();
	paste.format = format;
	SAY("files done");
	S->pastes++;
}

static void paste_file_done(void)
{
	fake_pasted_file file = { .size = described_size(paste.done), .bytes = paste.bytes };
	const uint8_t *at = paste.list + 4 + (size_t)paste.done * DESCRIPTOR;
	described_path(paste.done, file.path, sizeof(file.path));
	file.flags = read32(at);
	file.attributes = read32(at + 36);
	file.modified = (uint64_t)read32(at + 60) << 32 | read32(at + 56);
	file.good = !paste.failed;
	EVP_DigestFinal_ex(paste.hash, file.sha256, NULL);
	char hex[65];
	for (int i = 0; i < 32; i++)
		snprintf(hex + i * 2, 3, "%02x", file.sha256[i]);
	if (described_folder(paste.done))
		SAY("folder %s", file.path);
	else if (paste.failed)
		SAY("file %s FAILED", file.path);
	else
		SAY("file %s %llu %s", file.path, (unsigned long long)file.bytes, hex);
	if (S->pasted < FAKE_PASTED)
		S->pasted_files[S->pasted] = file;
	S->pasted++;
	S->pasted_bad += paste.failed;
	paste.done++;
	paste.failed = false;
	paste.bytes = 0;
	EVP_DigestInit_ex(paste.hash, EVP_sha256(), NULL);
}

static void ask_for_part(freerdp_peer *peer, uint32_t file, uint32_t flags, uint64_t offset,
                         uint32_t len)
{
	const uint32_t request[] = { ++paste.stream, file, flags, (uint32_t)offset,
		                         (uint32_t)(offset >> 32), len, paste.lock };
	clipboard_send(peer, ASK_FILE, 0, request, paste.lock ? 28 : 24);
	paste.open[paste.open_count].stream = paste.stream;
	paste.open[paste.open_count].file = file;
	paste.open[paste.open_count].flags = flags;
	paste.open[paste.open_count++].len = len;
}

static void paste_go_on(freerdp_peer *peer)
{
	const uint32_t part = S->paste_part > 0 ? (uint32_t)S->paste_part : 256 * 1024;
	while (paste.running && !paste.wants_list) {
		// Everything asked for and answered?
		while (paste.done < paste.ask_file &&
		       (paste.open_count == 0 || paste.open[0].file > paste.done))
			paste_file_done();
		if (paste.done == paste.count) {
			paste_end(peer);
			return;
		}
		if (paste.open_count == IN_FLIGHT || paste.ask_file == paste.count)
			return;
		const uint32_t file = paste.ask_file, step = paste.ask_step++;
		const uint64_t size = described_size(file);
		uint64_t offset = step > 0 ? (uint64_t)(step - 1) * part : 0;
		bool more = step == 0 || offset < size;
		if (S->paste_sample && step > 0) { // start, across 4 GB, end
			const uint64_t offsets[SAMPLES] = { 0, 0xFFFFFFFFull - part / 2, size - part };
			more = step <= SAMPLES;
			offset = more ? offsets[step - 1] : 0;
		}
		if (described_folder(file) || (paste.failed && paste.done == file) || !more) {
			paste.ask_file++;
			paste.ask_step = 0;
		} else if (step == 0) {
			ask_for_part(peer, file, FILE_SIZE, 0, 8);
		} else { // at the end of a file, a program asks for more than there is
			ask_for_part(peer, file, FILE_RANGE, offset, part);
		}
	}
}

// Returns whether the answer belongs to a paste.
static bool paste_got_list(freerdp_peer *peer, bool good, const uint8_t *data, size_t len)
{
	if (!paste.wants_list)
		return false;
	paste.wants_list = false;
	if (!good || len < 4 || len != 4 + (uint64_t)read32(data) * DESCRIPTOR) {
		SAY("no list of files%s", good ? ", INVALID" : "");
		S->bad_file_lists++;
		paste.count = 0;
	} else {
		paste.list = malloc(len);
		memcpy(paste.list, data, len);
		paste.count = read32(data);
	}
	paste.hash = EVP_MD_CTX_new();
	EVP_DigestInit_ex(paste.hash, EVP_sha256(), NULL);
	paste_go_on(peer);
	return true;
}

static bool paste_got_part(freerdp_peer *peer, bool good, const uint8_t *data, size_t len)
{
	if (!paste.running || paste.open_count == 0)
		return false;
	const uint32_t file = paste.open[0].file;
	const uint64_t size = described_size(file);
	if (len < 4 || read32(data) != paste.open[0].stream) {
		S->mixed_up_answers++;
		good = false;
	}
	// A file is finished before the first answer for the next one.
	while (paste.done < file)
		paste_file_done();
	if (good && paste.open[0].flags == FILE_SIZE) {
		good = len == 12 && ((uint64_t)read32(data + 8) << 32 | read32(data + 4)) == size;
	} else if (good) {
		// All that was asked for, except at the end of the file
		good = S->paste_sample ? len - 4 == paste.open[0].len
		                       : len - 4 == MIN(size - paste.bytes, paste.open[0].len);
		EVP_DigestUpdate(paste.hash, data + 4, len - 4);
		paste.bytes += len - 4;
	}
	paste.failed = paste.failed || !good;
	paste.open_count--;
	memmove(paste.open, paste.open + 1, (size_t)paste.open_count * sizeof(paste.open[0]));
	paste_go_on(peer);
	return true;
}

#endif
