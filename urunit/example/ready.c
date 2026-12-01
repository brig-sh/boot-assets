// A program to embed in urunit for the build check in ci.yml: it reports
// readiness on the descriptor --ready-fd names, says so on stdout (the
// kernel log, under urunit), and exits.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	for (int i = 1; i + 1 < argc; i++) {
		if (strcmp(argv[i], "--ready-fd") == 0) {
			int fd = atoi(argv[i + 1]);

			if (write(fd, "1", 1) != 1)
				return 1;
			close(fd);
		}
	}
	printf("%s: embedded program ran\n", argv[0]);
	return 0;
}
