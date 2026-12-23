// The fake server on its own, to try the app against. See Scripts/fake-rdp-server.sh.
#include "fake_rdp_server.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void *commands(void *argument)
{
	fake_server *server = argument;
	char line[1024];
	int width = 0, height = 0;
	while (fgets(line, sizeof(line), stdin)) {
		line[strcspn(line, "\r\n")] = 0;
		if (strcmp(line, "cert 1") == 0)
			server->certificate = 0;
		else if (strcmp(line, "cert 2") == 0)
			server->certificate = 1;
		else if (strcmp(line, "drop") == 0)
			server->end = FAKE_END_RESET;
		else if (strcmp(line, "logoff") == 0)
			server->end = FAKE_END_LOGOFF;
		else if (strcmp(line, "takeover") == 0)
			server->end = FAKE_END_OTHER_USER;
		else if (strcmp(line, "redirect") == 0)
			server->redirect = 1;
		else if (strncmp(line, "copy ", 5) == 0) {
			const char *text = line + 5;
			uint32_t len = 0;
			for (; *text; text++) {
				server->text[len++] = (uint8_t)*text; // ASCII as UTF-16
				server->text[len++] = 0;
			}
			server->text[len++] = 0;
			server->text[len++] = 0;
			server->text_len = len;
			server->offer = 1;
		} else if (strcmp(line, "paste") == 0)
			server->paste = 1;
		else if (strncmp(line, "part ", 5) == 0)
			server->paste_part = atoi(line + 5) * 1024;
		else if (strncmp(line, "delay ", 6) == 0)
			server->resize_delay = atoi(line + 6);
		else if (strncmp(line, "paint ", 6) == 0)
			server->paint_ms = atoi(line + 6);
		else if (strncmp(line, "ignore ", 7) == 0)
			server->ignore_sizes = atoi(line + 7);
		else if (strcmp(line, "display on") == 0 || strcmp(line, "display off") == 0)
			server->no_display_control = line[9] == 'f';
		else if (strcmp(line, "graphics on") == 0 || strcmp(line, "graphics off") == 0)
			server->graphics = line[10] == 'n';
		else if (sscanf(line, "size %d %d", &width, &height) == 2 && width > 0 && height > 0) {
			server->force_height = height;
			server->force_width = width;
		} else if (strcmp(line, "quit") == 0)
			exit(0);
		else {
			printf("unknown command; see the top of Scripts/fake-rdp-server.sh\n");
			fflush(stdout);
			continue;
		}
		printf("ok %s\n", line);
		fflush(stdout);
	}
	return NULL; // no more input: keep serving
}

int main(int argc, char **argv)
{
	if (argc != 3) {
		fprintf(stderr, "usage: %s <port file> <scratch folder>\n", argv[0]);
		return 2;
	}
	fake_server *server = calloc(1, sizeof(*server));
	const int listener = server ? fake_server_prepare(server, argv[2]) : -1;
	if (server) { // like Windows
		server->graphics = server->paint = 1;
		server->paint_ms = 150;
	}
	if (listener < 0) {
		fprintf(stderr, "could not start\n");
		return 1;
	}
	printf("address 127.0.0.1:%d\nuser %s\npassword %s\n", server->port, FAKE_USER, FAKE_PASSWORD);
	for (int i = 0; i < 2; i++) {
		printf("certificate %d sha256 ", i + 1);
		for (int j = 0; j < 32; j++)
			printf("%02x", server->sha256[i][j]);
		printf("\n");
	}
	fflush(stdout);

	// Written under another name first, so that nobody reads half a file.
	char temporary[1200];
	snprintf(temporary, sizeof(temporary), "%s.part", argv[1]);
	FILE *file = fopen(temporary, "w");
	if (!file || fprintf(file, "%d\n", server->port) < 0 || fclose(file) != 0 ||
	    rename(temporary, argv[1]) != 0) {
		fprintf(stderr, "could not write %s\n", argv[1]);
		return 1;
	}
	pthread_t thread;
	pthread_create(&thread, NULL, commands, server);
	fake_server_run(server, listener, true);
}
