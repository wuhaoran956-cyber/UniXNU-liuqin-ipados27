/* SPDX-License-Identifier: BSD-2-Clause-Patent
 * Host unit test for liuqin (SM8475) M2/M3 platform-sleep board callbacks (LiuqinSleepCore.h).
 * Build & run: clang -std=c99 -Wall -Wextra -Werror -I package package/tests/liuqin_sleep_board_host.c -o /tmp/lsbh && /tmp/lsbh */
#define SHENG_SLEEP_TARGET_LIUQIN 1
#include "LiuqinSleepCore.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint32_t regs[SS_MAX_GPIO][4];
    unsigned reads;
    unsigned writes;
    unsigned faults;
    const ss_platform_t *p;
} fake_mmio_t;

static int g_fail;
static int g_power_stub_ret;
static unsigned g_power_stub_calls;

#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

static int power_stub(void)
{
    g_power_stub_calls++;
    return g_power_stub_ret;
}

static uint32_t *slot(fake_mmio_t *f, uint32_t off)
{
    unsigned pin = off / SS_TLMM_STRIDE;
    if (pin >= SS_MAX_GPIO || !ss_pin_usable(f->p, pin)) {
        f->faults++;
        return NULL;
    }
    return &f->regs[pin][(off % SS_TLMM_STRIDE) / 4u];
}

static uint32_t rd_cb(void *ctx, uint32_t off)
{
    fake_mmio_t *f = (fake_mmio_t *)ctx;
    uint32_t *s = slot(f, off);
    f->reads++;
    return s ? *s : 0u;
}

static void wr_cb(void *ctx, uint32_t off, uint32_t v)
{
    fake_mmio_t *f = (fake_mmio_t *)ctx;
    uint32_t *s = slot(f, off);
    f->writes++;
    if (s) *s = v;
}

static void init_fake(fake_mmio_t *f)
{
    const ss_platform_t *p = ss_platform_liuqin();
    memset(f, 0, sizeof(*f));
    f->p = p;
    /* Mirror real M1 hardware state: GPIO 21 (Touch) = 0x77, GPIO 79 (BT IBS) = 0x79, Hall 10/23 = 0xe2. */
    f->regs[21][2] = 0x77u;
    f->regs[79][2] = 0x79u;
    f->regs[10][2] = 0xe2u;
    f->regs[23][2] = 0xe2u;
}

static void test_m2_observe_zero_writes(void)
{
    static fake_mmio_t f, orig;
    static ls_state_t st;
    init_fake(&f);
    orig = f;
    ss_mmio_t io = { &f, rd_cb, wr_cb };
    ls_init(&st, io, SS_F_OBSERVE | SS_F_HALL_WAKE, power_stub);

    g_power_stub_calls = 0;
    g_power_stub_ret = 1;

    ls_prepare(&st);
    CHECK(st.armed == 1);
    CHECK(st.last_masked == 2);
    CHECK(f.writes == 0);
    CHECK(f.faults == 0);

    /* Non-SPMI INTIDs must never call power_stub. */
    CHECK(ls_should_wake(&st, 240u) == 0);
    CHECK(ls_should_wake(&st, 30u) == 0);
    CHECK(g_power_stub_calls == 0);
    CHECK(st.reject_other_intid == 2);

    /* SPMI 513 with non-power peripheral returns 0. */
    g_power_stub_ret = 0;
    CHECK(ls_should_wake(&st, 513u) == 0);
    CHECK(st.reject_spmi_not_power == 1);

    /* SPMI 513 with power key returns 1. */
    g_power_stub_ret = 1;
    CHECK(ls_should_wake(&st, 513u) == 1);
    CHECK(st.wake_power == 1);

    ls_restore(&st);
    CHECK(st.armed == 0);
    CHECK(st.last_restored == 2);
    CHECK(st.ss.writes_blocked == 4);
    CHECK(f.writes == 0);
    CHECK(f.faults == 0);
    CHECK(memcmp(f.regs, orig.regs, sizeof(f.regs)) == 0);
}

static void test_idempotent_and_1000_cycles(void)
{
    static fake_mmio_t f, orig;
    static ls_state_t st;
    unsigned i;
    init_fake(&f);
    orig = f;
    ss_mmio_t io = { &f, rd_cb, wr_cb };
    ls_init(&st, io, 0u, NULL);

    /* Stray restore before prepare is a no-op. */
    ls_restore(&st);
    CHECK(st.stray_restore == 1);
    CHECK(f.writes == 0);

    /* Nested prepare & double restore. */
    ls_prepare(&st);
    ls_prepare(&st);
    CHECK(st.nested_prepare == 1);
    CHECK(st.armed == 1);
    CHECK(ls_should_wake(&st, 513u) == 0); /* NULL power_check => 0 */
    ls_restore(&st);
    ls_restore(&st);
    CHECK(st.stray_restore == 2);
    CHECK(st.armed == 0);
    CHECK(memcmp(f.regs, orig.regs, sizeof(f.regs)) == 0);

    /* 1000 sleep/wake cycles. */
    for (i = 0; i < 1000u; i++) {
        ls_prepare(&st);
        ls_restore(&st);
    }
    CHECK(f.faults == 0);
    CHECK(st.armed == 0);
    CHECK(memcmp(f.regs, orig.regs, sizeof(f.regs)) == 0);
}

int main(void)
{
    test_m2_observe_zero_writes();
    test_idempotent_and_1000_cycles();
    if (g_fail) {
        printf("liuqin_sleep_board_host: %d FAILED\n", g_fail);
        return 1;
    }
    printf("liuqin_sleep_board_host: PASS\n");
    return 0;
}
