/* Give only XZ's diagnostic stream a terminal, never its binary stdin/stdout.
 * XZ then reports its own worker progress. The parent owns the PTY and reaps
 * the child; no polling signals or additional archive-data copies are needed. */
#define _DEFAULT_SOURCE 1
#define _DARWIN_C_SOURCE 1
#include <errno.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <util.h>
#else
#include <pty.h>
#endif

static volatile sig_atomic_t pendingSignal;
static void rememberSignal(int signalNumber) { pendingSignal = signalNumber; }

static void publishSample(const char *line, FILE *samples)
{
    /* LC_ALL=C fixes the decimal separator and binary unit names. XZ prints
     * compressed / uncompressed sizes, even when stdin has unknown length. */
    const char *separator = strchr(line, '/');
    double value;
    char unit[8], ratioMarker;
    if (!separator || !strchr(line, '%') ||
        sscanf(separator + 1, " %lf %7s %c", &value, unit, &ratioMarker) != 3 ||
        (ratioMarker != '=' && ratioMarker != '>') || !isfinite(value) || value < 0)
        return;
    const char *const units[] = {"B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"};
    double multiplier = 1;
    for (size_t index = 0; index < sizeof units / sizeof units[0]; ++index) {
        if (strcmp(unit, units[index]) == 0) {
            /* Samples are advisory; a failed write must not stop compression. */
            if (isfinite(value * multiplier)) {
                (void)fprintf(samples, "%.0f\n", value * multiplier);
                (void)fflush(samples);
            }
            return;
        }
        multiplier *= 1024;
    }
}

static int directFallback(char **arguments)
{
    fprintf(stderr, "Progress unavailable: cannot initialize XZ progress monitor.\n");
    execvp(arguments[0], arguments);
    perror("xz");
    return 127;
}

int main(int argc, char **argv)
{
    if (argc < 5) return 2;
    /* argv: bytes-file, diagnostic-file, xz, original xz arguments... */
    FILE *samples = fopen(argv[1], "w");
    FILE *diagnostics = fopen(argv[2], "w");
    int master, slave;
    if (!samples || !diagnostics || openpty(&master, &slave, NULL, NULL, NULL) != 0) {
        if (samples) fclose(samples);
        if (diagnostics) fclose(diagnostics);
        return directFallback(argv + 3);
    }
    struct sigaction action = {0};
    action.sa_handler = rememberSignal;
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGINT, &action, NULL) || sigaction(SIGTERM, &action, NULL) ||
        sigaction(SIGHUP, &action, NULL)) {
        close(master); close(slave); fclose(samples); fclose(diagnostics);
        return directFallback(argv + 3);
    }
    const pid_t child = fork();
    if (child < 0) {
        close(master); close(slave); fclose(samples); fclose(diagnostics);
        return directFallback(argv + 3);
    }
    if (child == 0) {
        /* Do not inherit the monitor's signal handlers during exec setup. */
        (void)signal(SIGINT, SIG_DFL);
        (void)signal(SIGTERM, SIG_DFL);
        (void)signal(SIGHUP, SIG_DFL);
        close(master);
        close(fileno(samples)); close(fileno(diagnostics));
        if (dup2(slave, STDERR_FILENO) < 0) _exit(126);
        if (slave != STDERR_FILENO) close(slave);
        /* Reuse argv slots to insert --verbose without a separate allocation. */
        argv[2] = argv[3];
        argv[3] = "--verbose";
        execvp(argv[2], argv + 2);
        perror("xz");
        _exit(127);
    }
    close(slave);
    /* Only XZ owns the data-pipeline ends; early exit propagates normally. */
    close(STDIN_FILENO); close(STDOUT_FILENO);
    char buffer[4096], line[1024];
    size_t length = 0;
    int oversized = 0;
    for (;;) {
        if (pendingSignal) {
            const int signalNumber = pendingSignal;
            pendingSignal = 0;
            (void)kill(child, signalNumber);
        }
        struct pollfd descriptor = {.fd = master, .events = POLLIN};
        const int ready = poll(&descriptor, 1, 200);
        if (ready == 0 || (ready < 0 && errno == EINTR)) continue;
        if (ready < 0) break;
        const ssize_t count = read(master, buffer, sizeof buffer);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) break; /* PTY EOF is EIO on some systems. */
        (void)fwrite(buffer, 1, (size_t)count, diagnostics);
        (void)fflush(diagnostics);
        for (ssize_t index = 0; index < count; ++index) {
            const char character = buffer[index];
            if (character == '\r' || character == '\n') {
                if (length && !oversized) {
                    line[length] = '\0';
                    publishSample(line, samples);
                }
                length = 0; oversized = 0;
            } else if (length < sizeof line - 1) line[length++] = character;
            else oversized = 1;
        }
    }
    close(master); fclose(samples); fclose(diagnostics);
    int status;
    for (;;) {
        if (pendingSignal) {
            const int signalNumber = pendingSignal;
            pendingSignal = 0;
            (void)kill(child, signalNumber);
        }
        if (waitpid(child, &status, 0) == child) break;
        if (errno != EINTR) { perror("waitpid"); return 1; }
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) :
           WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 1;
}
