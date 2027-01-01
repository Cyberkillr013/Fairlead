// The made-up desktop that fake_rdp_server.c shows: a plain wallpaper, two windows and a
// taskbar. Calm on purpose, because people look at it while testing. It is not symmetric, so
// a flipped or shifted picture is noticed, and no pixel is 0x000000, which stands for "not
// painted yet". Colours are 0xRRGGBB, (0, 0) is the top left.
#ifndef TEST_DESKTOP_H
#define TEST_DESKTOP_H

#include <stdbool.h>
#include <stdint.h>

// What a click, or the tests' small change of the picture, leaves behind.
#define TEST_DESKTOP_MARK 0x7F9DBBu

typedef struct {
	int left, top, width, height;
} desktop_box;

static inline bool desktop_inside(desktop_box b, int x, int y)
{
	return x >= b.left && y >= b.top && x < b.left + b.width && y < b.top + b.height;
}

// Like desktop_inside, with rounded corners.
static inline bool desktop_rounded(desktop_box b, int x, int y, int radius)
{
	if (!desktop_inside(b, x, y))
		return false;
	const int right = b.left + b.width - 1, bottom = b.top + b.height - 1;
	const int dx = x < b.left + radius ? b.left + radius - x
	               : x > right - radius ? x - (right - radius)
	                                    : 0;
	const int dy = y < b.top + radius ? b.top + radius - y
	               : y > bottom - radius ? y - (bottom - radius)
	                                     : 0;
	return dx * dx + dy * dy <= radius * radius;
}

// `part` of 256 of the way from one colour to another
static inline uint32_t desktop_mix(uint32_t from, uint32_t to, int part)
{
	uint32_t mixed = 0;
	for (int shift = 0; shift <= 16; shift += 8) {
		const int a = (int)(from >> shift & 0xFF), b = (int)(to >> shift & 0xFF);
		mixed |= (uint32_t)(a + (b - a) * part / 256) << shift;
	}
	return mixed;
}

// Grey lines instead of text. `seed` varies their length.
static inline bool desktop_text(desktop_box b, int x, int y, int spacing, int seed)
{
	if (!desktop_inside(b, x, y))
		return false;
	const int line = (y - b.top) / spacing, within = (y - b.top) % spacing;
	const int percent = 45 + (line * 37 + seed * 23) % 50;
	const bool blank = (line + seed) % 5 == 4; // between paragraphs
	const int across = x - b.left;
	const bool gap = across / 7 % 9 == (line * 5 + seed) % 9 && across % 63 % 7 < 5; // words
	return within < 3 && !blank && !gap && across < b.width * percent / 100;
}

static inline bool desktop_window(desktop_box w, int x, int y, int kind, uint32_t *color)
{
	if (!desktop_rounded(w, x, y, 7))
		return false;
	const int bar = 30, dx = x - w.left, dy = y - w.top;
	const int right = w.width - dx;
	*color = kind == 0 ? 0xF7F8FA : 0xF1F3F6;
	if (dy < bar) {
		*color = kind == 0 ? 0xDFE5EC : 0xD5DCE5;
		const desktop_box title = { w.left + 38, w.top + 13, w.width / 4, 4 };
		const desktop_box icon = { w.left + 13, w.top + 8, 14, 14 };
		if (desktop_inside(title, x, y))
			*color = 0x8993A0;
		else if (desktop_rounded(icon, x, y, 3))
			*color = kind == 0 ? 0x7391AE : 0x84A08F;
		else if (dy >= 14 && dy < 16 && right > 74 && right <= 84) // minimise
			*color = 0x7C8794;
		else if (dy >= 10 && dy < 20 && right > 42 && right <= 52 && // maximise
		         (dy == 10 || dy == 19 || right == 43 || right == 52))
			*color = 0x7C8794;
		else if (dy >= 10 && dy < 20 && (right - 11 == dy - 10 || right - 11 == 19 - dy)) // close
			*color = 0x7C8794;
	} else if (kind == 0) { // a document with a list beside it
		const int side = w.width / 4;
		const desktop_box list = { w.left + 16, w.top + bar + 18, side - 32, w.height - bar - 36 };
		const desktop_box head = { w.left + side + 28, w.top + bar + 24, w.width / 4, 7 };
		const desktop_box text = { w.left + side + 28, w.top + bar + 52, w.width - side - 60,
			                       w.height - bar - 76 };
		if (dx < side)
			*color = desktop_text(list, x, y, 24, 2) ? 0xA9B1BB : 0xE9EDF2;
		else if (desktop_inside(head, x, y))
			*color = 0x6F7985;
		else if (desktop_text(text, x, y, 15, 1))
			*color = 0xAEB5BE;
	} else { // rows, one of them chosen
		const int row = (dy - bar) / 28, within = (dy - bar) % 28;
		const desktop_box text = { w.left + 46, w.top + bar + 13, w.width - 70, w.height - bar - 20 };
		const desktop_box icon = { w.left + 18, w.top + bar + row * 28 + 7, 14, 14 };
		if (row == 2)
			*color = 0xD3DFEB;
		else if (within == 27)
			*color = 0xE3E7EC;
		if (icon.top + icon.height < w.top + w.height - 6 && desktop_rounded(icon, x, y, 4))
			*color = row % 3 == 1 ? 0xB9A98E : 0x93A7BC;
		else if (desktop_text(text, x, y, 28, 3))
			*color = 0xA4ACB6;
	}
	return true;
}

static inline uint32_t picture(uint32_t px, uint32_t py, uint32_t pwidth, uint32_t pheight)
{
	const int x = (int)px, y = (int)py, width = (int)pwidth, height = (int)pheight;
	const int bar = 44; // the taskbar
	uint32_t color;

	if (y >= height - bar) {
		static const uint32_t icons[] = { 0x8FA3B8, 0xC9B48D, 0x88A99B, 0x9A94B5, 0xB5979A };
		const int from_right = width - x, dy = y - (height - bar);
		if (dy == 0)
			return 0x33455B;
		for (int i = 0; i < 5; i++) {
			const desktop_box icon = { 18 + i * 42, height - bar + 12, 21, 21 };
			if (desktop_rounded(icon, x, y, 5))
				return icons[i];
		}
		if (dy >= 38 && dy < 41 && x >= 60 && x < 81) // the open program
			return 0x9DB4CC;
		if ((dy >= 14 && dy < 17 && from_right > 18 && from_right <= 58) || // time and date
		    (dy >= 26 && dy < 29 && from_right > 18 && from_right <= 74))
			return 0xA3B1C1;
		return 0x1C2939;
	}

	const desktop_box front = { width * 9 / 100, height * 11 / 100, width * 52 / 100,
		                        height * 58 / 100 };
	const desktop_box behind = { width * 54 / 100, height * 30 / 100, width * 36 / 100,
		                         height * 51 / 100 };
	if (desktop_window(front, x, y, 0, &color))
		return color;

	uint32_t under;
	if (!desktop_window(behind, x, y, 1, &under)) {
		// Wallpaper: dark blue, a little lighter towards the lower right, with a soft glow
		const int64_t gx = x - width * 7 / 10, gy = y - height * 2 / 10;
		const int64_t size = (int64_t)width * width / 3 + 1;
		const int64_t glow = 90 * (size - gx * gx - 2 * gy * gy) / size;
		const int slope = (x * 100 / width + y * 156 / height);
		under = desktop_mix(desktop_mix(0x16263D, 0x25466A, slope), 0x4A7196,
		                    glow > 0 ? (int)glow : 0);
	}
	// Soft shadows below the windows
	const desktop_box boxes[] = { front, behind };
	for (int i = 0; i < 2; i++) {
		if (i == 1 && desktop_rounded(behind, x, y, 7))
			break;
		const desktop_box reach = { boxes[i].left - 12, boxes[i].top - 7, boxes[i].width + 24,
			                        boxes[i].height + 24 };
		if (!desktop_inside(reach, x, y))
			continue;
		for (int far = 1; far <= 12; far++) {
			const desktop_box grown = { boxes[i].left - far, boxes[i].top - far + 5,
				                        boxes[i].width + 2 * far, boxes[i].height + 2 * far };
			if (desktop_rounded(grown, x, y, 7 + far)) {
				under = desktop_mix(under, 0x0B1420, (13 - far) * 8);
				break;
			}
		}
	}
	return under;
}

#endif
