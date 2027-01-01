// Compares a PNG with the desktop that the fake RDP server draws. See Scripts/check-rdp-picture.sh
#include "test_desktop.h"

#include <ImageIO/ImageIO.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv)
{
	if (argc != 2)
		return 2;
	CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1],
	                                                       (CFIndex)strlen(argv[1]), false);
	CGImageSourceRef source = url ? CGImageSourceCreateWithURL(url, NULL) : NULL;
	CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
	if (!image) {
		fprintf(stderr, "cannot read %s\n", argv[1]);
		return 2;
	}
	const size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
	// The picture's own colour space, so that nothing is converted
	CGColorSpaceRef space = CGImageGetColorSpace(image);
	if (!space || CGColorSpaceGetModel(space) != kCGColorSpaceModelRGB)
		space = CGColorSpaceCreateDeviceRGB();
	uint8_t *pixels = calloc(height, width * 4);
	CGContextRef context = CGBitmapContextCreate(
	    pixels, width, height, 8, width * 4, space,
	    (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
	if (!context)
		return 2;
	CGContextDrawImage(context, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height), image);

	size_t wrong = 0;
	for (size_t y = 0; y < height; y++) {
		for (size_t x = 0; x < width; x++) {
			const uint8_t *seen = pixels + (y * width + x) * 4; // blue, green, red
			const uint32_t wanted =
			    picture((uint32_t)x, (uint32_t)y, (uint32_t)width, (uint32_t)height);
			bool same = true;
			for (int i = 0; i < 3; i++) // a PNG may have been rounded by one or two
				same = same && abs(seen[i] - (int)(wanted >> (8 * i) & 0xFF)) <= 2;
			wrong += !same;
		}
	}
	printf("%zux%zu: %zu wrong pixels\n", width, height, wrong);
	return wrong > 0;
}
