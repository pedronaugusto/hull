/* What ThreadSanitizer's run of the tests leaves out of its reports, by the
 * library at fault. Its runtime calls this function as it starts, before
 * anything may be instrumented. build.zig compiles the file into the runner's
 * test program of that run alone. */

#if defined(__APPLE__)
__attribute__((visibility("default"), weak))
#endif
__attribute__((no_sanitize("thread"), used))
const char *__tsan_default_suppressions(void)
{
    return
        /* libdbus, which SDL loads on Linux, takes two locks of one connection
         * in one order as it sends and in the other as it removes a filter,
         * both on the main thread. Both locks are its own. */
        "deadlock:libdbus-1.so.3\n";
}
