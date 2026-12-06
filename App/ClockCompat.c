/*
 * 让 iOS 上的 Rust std 时钟能正常工作。
 *
 * 背景：Rust std 在 Apple 平台用 `clock_gettime(CLOCK_UPTIME_RAW, ...)` 实现
 * `std::time::Instant::now()`。但 `CLOCK_UPTIME_RAW`(8) 只在 macOS 上可用，
 * iOS（真机 / 模拟器都一样）调它返回 EINVAL(22)，std 内部直接 unwrap panic：
 *
 *   panicked at library/std/src/sys/pal/unix/time.rs:107
 *   called `Result::unwrap()` on an `Err` value: Os { code: 22, ... }
 *
 * 而 tokio 建 runtime 时（`Driver::new` → `Clock::new`）**无条件**调
 * `Instant::now()`，所以在 iOS 上只要建 runtime 就崩，BT 引擎根本起不来。
 * （tokio 1.54 把 create_clock 从 `if enable_time` 里挪出来了。）
 *
 * 这里覆盖同名符号，把 CLOCK_UPTIME_RAW 映射到 iOS 支持的 CLOCK_MONOTONIC。
 * 只影响本进程内通过符号绑定的调用（也就是 Rust 侧），系统库内部不受影响。
 */

#include <time.h>
#include <dlfcn.h>
#include <sys/time.h>
#include <stddef.h>

#ifndef CLOCK_UPTIME_RAW
#define CLOCK_UPTIME_RAW 8
#endif

typedef int (*bs_clock_gettime_fn)(clockid_t, struct timespec *);

int clock_gettime(clockid_t clk_id, struct timespec *tp) {
    static bs_clock_gettime_fn real_fn = NULL;
    static int resolved = 0;

    if (!resolved) {
        resolved = 1;
        // RTLD_NEXT：下一个定义（即 libsystem 的实现），避免递归调到自己
        real_fn = (bs_clock_gettime_fn)dlsym(RTLD_NEXT, "clock_gettime");
    }

    clockid_t mapped = (clk_id == CLOCK_UPTIME_RAW) ? CLOCK_MONOTONIC : clk_id;

    if (real_fn != NULL) {
        return real_fn(mapped, tp);
    }

    // 兜底：拿不到系统实现时用 gettimeofday（精度够用，tokio 只要求单调递增）
    if (tp == NULL) {
        return -1;
    }
    struct timeval tv;
    if (gettimeofday(&tv, NULL) != 0) {
        return -1;
    }
    tp->tv_sec = tv.tv_sec;
    tp->tv_nsec = (long)tv.tv_usec * 1000L;
    return 0;
}
