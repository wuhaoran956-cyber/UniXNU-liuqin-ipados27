/* SPDX-License-Identifier: BSD-2-Clause-Patent
 * Host unit test for parameterized SM8475 (liuqin) multi-range TLMM sleep logic.
 * Build: clang -std=c99 -Wall -Wextra -Werror -I package package/tests/liuqin_sleep_host.c -o /tmp/lsh && /tmp/lsh
 */
#include "ShengSleep.h"
#include <stdio.h>
#include <string.h>

typedef struct {
    uint32_t regs[SS_MAX_GPIO][4];
    unsigned faults;
    unsigned writes;
    const ss_platform_t *p;
} fake_t;

static int g_fail;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

static uint32_t *fake_slot(fake_t *f, uint32_t off)
{
    unsigned pin = off / SS_TLMM_STRIDE;
    if (pin >= SS_MAX_GPIO || !ss_pin_usable(f->p, pin)) { f->faults++; return NULL; }
    return &f->regs[pin][(off % SS_TLMM_STRIDE) / 4u];
}

static uint32_t fake_rd(void *ctx, uint32_t off)
{
    uint32_t *s = fake_slot((fake_t *)ctx, off);
    return s ? *s : 0u;
}

static void fake_wr(void *ctx, uint32_t off, uint32_t v)
{
    fake_t *f = (fake_t *)ctx;
    uint32_t *s = fake_slot(f, off);
    f->writes++;
    if (s) *s = v;
}

static uint32_t cfg_for(unsigned pin)
{
    uint32_t hi = ((uint32_t)pin << 16) | 0x80000000u | (1u << 4);
    switch (pin % 3u) {
    case 0:  return hi | (SS_INTR_TARGET_KPSS << SS_INTR_TARGET_SHIFT) | SS_INTR_ENABLE;
    case 1:  return hi | (4u << SS_INTR_TARGET_SHIFT) | SS_INTR_ENABLE;
    default: return hi | (SS_INTR_TARGET_KPSS << SS_INTR_TARGET_SHIFT);
    }
}

static void fake_fill(fake_t *f, const ss_platform_t *p)
{
    unsigned pin;
    memset(f, 0, sizeof(*f));
    f->p = p;
    for (pin = 0; pin < p->ngpio; pin++)
        if (ss_pin_usable(p, pin)) f->regs[pin][2] = cfg_for(pin);
}

static ss_mmio_t mmio(fake_t *f) { ss_mmio_t m; m.ctx = f; m.rd = fake_rd; m.wr = fake_wr; return m; }

static void test_ranges(void)
{
    const ss_platform_t *p = ss_platform_liuqin();
    unsigned pin;
    for (pin = 28; pin <= 31; pin++) CHECK(!ss_pin_usable(p, pin));
    for (pin = 36; pin <= 39; pin++) CHECK(!ss_pin_usable(p, pin));
    CHECK(ss_pin_usable(p, 27));
    CHECK(ss_pin_usable(p, 32));
    CHECK(ss_pin_usable(p, 35));
    CHECK(ss_pin_usable(p, 40));
    CHECK(!ss_pin_usable(p, p->ngpio));
    CHECK(!ss_pin_usable(NULL, 0));
    CHECK(p->tlmm_intid == 240u && p->spmi_intid == 513u);
    CHECK(ss_pin_is_hall(p, 10) && ss_pin_is_hall(p, 23) && !ss_pin_is_hall(p, 171));
}

static void test_sheng_compat(void)
{
    const ss_platform_t *p = ss_platform_sheng();
    CHECK(!ss_pin_usable(p, 36) && !ss_pin_usable(p, 39));
    CHECK(ss_pin_usable(p, 28) && ss_pin_usable(p, 35) && ss_pin_usable(p, 40));
    CHECK(ss_pin_is_hall(p, 171));
    CHECK(sheng_sleep_power_wakes(0x80, 0) && !sheng_sleep_power_wakes(0, 0));
}

static void test_sleep_restore(uint32_t flags)
{
    static fake_t f, orig;
    static ss_ctx_t c;
    const ss_platform_t *p = ss_platform_liuqin();
    unsigned pin, masked, restored;

    fake_fill(&f, p);
    orig = f;
    ss_init(&c, p, mmio(&f), flags);

    masked = ss_sleep_mask(&c);
    CHECK(f.faults == 0);
    CHECK(masked > 0);
    for (pin = 0; pin < p->ngpio; pin++) {
        uint32_t o, n;
        if (!ss_pin_usable(p, pin)) continue;
        o = orig.regs[pin][2];
        n = f.regs[pin][2];
        if (pin % 3u == 0 && !((flags & SS_F_HALL_WAKE) && ss_pin_is_hall(p, pin)))
            CHECK(n == (o & ~SS_INTR_ENABLE));
        else
            CHECK(n == o);
    }

    restored = ss_wake_restore(&c);
    CHECK(restored == masked);
    CHECK(f.faults == 0);
    CHECK(f.writes == masked * 2u);
    for (pin = 0; pin < p->ngpio; pin++)
        CHECK(f.regs[pin][2] == orig.regs[pin][2]);
}

static void test_hall_armed(void)
{
    static fake_t f;
    static ss_ctx_t c;
    const ss_platform_t *p = ss_platform_liuqin();
    fake_fill(&f, p);
    f.regs[10][2] = cfg_for(0) | (10u << 16);
    f.regs[23][2] = cfg_for(0) | (23u << 16);
    ss_init(&c, p, mmio(&f), SS_F_HALL_WAKE);
    (void)ss_sleep_mask(&c);
    CHECK((f.regs[10][2] & SS_INTR_ENABLE) != 0);
    CHECK((f.regs[23][2] & SS_INTR_ENABLE) != 0);
    ss_init(&c, p, mmio(&f), 0);
    (void)ss_sleep_mask(&c);
    CHECK((f.regs[10][2] & SS_INTR_ENABLE) == 0);
    CHECK((f.regs[23][2] & SS_INTR_ENABLE) == 0);
}

static void test_observe_zero_writes(void)
{
    static fake_t f, orig;
    static ss_ctx_t c;
    const ss_platform_t *p = ss_platform_liuqin();
    fake_fill(&f, p);
    orig = f;
    ss_init(&c, p, mmio(&f), SS_F_OBSERVE);
    (void)ss_sleep_mask(&c);
    (void)ss_wake_restore(&c);
    CHECK(f.writes == 0);
    CHECK(f.faults == 0);
    CHECK(c.writes_blocked > 0);
    CHECK(memcmp(f.regs, orig.regs, sizeof(f.regs)) == 0);
}

int main(void)
{
    test_ranges();
    test_sheng_compat();
    test_sleep_restore(0);
    test_sleep_restore(SS_F_HALL_WAKE);
    test_hall_armed();
    test_observe_zero_writes();
    printf(g_fail ? "liuqin_sleep_host: %d FAILED\n" : "liuqin_sleep_host: PASS\n", g_fail);
    return g_fail ? 1 : 0;
}
