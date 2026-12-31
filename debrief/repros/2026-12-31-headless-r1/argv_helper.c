#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "--exec-empty-argv0") == 0) {
        char *child_argv[] = { "", "--flag", "hello world", "", "caf\xc3\xa9", "sleep", NULL };
        execv(argv[0], child_argv);
        perror("execv");
        return 1;
    }
    if (argc >= 2 && strcmp(argv[1], "--exec-many-args") == 0) {
        int count = 4100;
        char **child_argv = calloc((size_t)count + 1, sizeof(char *));
        if (!child_argv) return 2;
        child_argv[0] = argv[0];
        for (int i = 1; i < count - 1; i++) child_argv[i] = "a";
        child_argv[count - 1] = "sleep";
        child_argv[count] = NULL;
        execv(argv[0], child_argv);
        perror("execv");
        return 1;
    }
    printf("READY:%d\n", getpid());
    fflush(stdout);
    sleep(10);
    return 0;
}
