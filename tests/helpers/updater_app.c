// A stand-in for Splack in the updater's tests. It opens no window and is never registered with macOS.
//   Splack wait       stay open, like a second copy
//   Splack install SHA256    ask the updater to install, record its reply and quit
//   Splack            start as Resources/mode says: "good" reports in, "crash" exits, "silent" stays open
#include <libgen.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;
static char folder[4096];

static void ask(const char *verb, const char *file, char *digest) {
    char helper[4200], path[4200];
    snprintf(helper, sizeof helper, "%s/updater", folder);
    snprintf(path, sizeof path, "%s/%s", getenv("SPLACK_FIXTURE"), file);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, 1, path, 0x0601 /* write, create, truncate */, 0600);
    char *argv[] = {helper, (char *)verb, digest, NULL};
    pid_t pid;
    if (posix_spawn(&pid, helper, &actions, NULL, argv, environ) == 0) waitpid(pid, NULL, 0);
    posix_spawn_file_actions_destroy(&actions);
    if (!digest) return;
    // The test updater writes compact JSON. Echo its one-time restart token
    // only when it explicitly asked this stand-in to quit.
    char body[8192];
    FILE *input = fopen(path, "r");
    if (!input) return;
    size_t n = fread(body, 1, sizeof body - 1, input);
    fclose(input);
    body[n] = 0;
    const char *field = "\"restart\":\"";
    const char *token = strstr(body, field);
    if (!strstr(body, "\"leaving\":true") || !token) return;
    token += strlen(field);
    if (strcspn(token, "\"") != 36) return;
    snprintf(path, sizeof path, "%s/support/Splack/updates/.restart", getenv("SPLACK_FIXTURE"));
    FILE *out = fopen(path, "wx");
    if (out) { fwrite(token, 1, 36, out); fclose(out); }
}

int main(int argc, char **argv) {
    char raw[4096], real[4096], path[4200], mode[32] = "";
    uint32_t size = sizeof raw;
    if (_NSGetExecutablePath(raw, &size) != 0 || !realpath(raw, real)) return 9;
    strcpy(folder, dirname(real));
    alarm(60);
    if (argc > 1 && !strcmp(argv[1], "wait")) for (;;) pause();
    if (argc > 1 && !strcmp(argv[1], "install")) { ask("install", "reply", argv[2]); return 0; }

    snprintf(path, sizeof path, "%s/../Resources/mode", folder);
    FILE *file = fopen(path, "r");
    if (!file || !fgets(mode, sizeof mode, file)) return 9;
    fclose(file);
    snprintf(path, sizeof path, "%s/launched", getenv("SPLACK_FIXTURE"));
    if ((file = fopen(path, "a"))) { fprintf(file, "%s;", mode); fclose(file); }
    if (!strncmp(mode, "crash", 5)) return 1;
    if (!strncmp(mode, "good", 4)) ask("status", "status", NULL);
    sleep(4);
    return 0;
}
