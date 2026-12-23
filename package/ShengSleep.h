// SPDX-License-Identifier: BSD-2-Clause-Patent
// sheng's wake sources for platform sleep (boot-arg platform-sleep=1; drivers/ArmCpu/ArmCpuSleep.h), the logic ShengSleep.cpp and
// ButtonProbe.cpp apply while the boot core waits alone with interrupts masked:
// - the lid: the hall sensor on TLMM GPIO 171 (active low: 0 closed), on the TLMM summary interrupt, SPI 208 (INTID 240). Asleep, every
//   other pin that interrupts the application processor has its INTR_CFG enable off, so that only the lid can raise the summary. When
//   the lid was closed as the sleep began (or is closed when the wait is prepared), the lid pin is level high while asleep: a lid opened
//   before the wait started keeps the interrupt pending, so the wait ends at once.
// - the power key: PMK8550 PON interrupt bit 7, on the SPMI arbiter's interrupt (PDC pin 1, SPI 481, INTID 513). Pressed in its
//   real-time status or in its latched status (a short press may be over before the check runs).
// The press that woke the system and its release are not reported to macOS. Host-tested by tests/sheng_sleep_host.c.
#ifndef SHENG_SLEEP_H
#define SHENG_SLEEP_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define SHENG_SLEEP_GPIO_COUNT 210u
#define SHENG_SLEEP_LID_GPIO 171u
// gpio-reserved-ranges = <36 4> (sm8550-xiaomi-sheng.dts): secure pins, where any access aborts.
#define SHENG_SLEEP_RESERVED_FIRST 36u
#define SHENG_SLEEP_RESERVED_COUNT 4u
#define SHENG_SLEEP_LID_INTID (32u + 208u)
#define SHENG_SLEEP_POWER_INTID (32u + 481u)
// INTR_CFG: bit 0 enable, 1 polarity, 3:2 detection (0 level, 1 rising, 2 falling, 3 both); bit 4 raw status and 7:5 target untouched.
#define SHENG_SLEEP_INTR_ENABLE 1u
#define SHENG_SLEEP_INTR_POLARITY (1u << 1)
#define SHENG_SLEEP_INTR_DETECTION (3u << 2)
// INTR_CFG bits 7:5, the processor the pin interrupts: 3 the application processor (KeyboardProbe.cpp sets it so).
#define SHENG_SLEEP_INTR_TARGET(cfg) (((cfg) >> 5) & 7u)
#define SHENG_SLEEP_TARGET_AP 3u
#define SHENG_SLEEP_POWER_BIT 0x80u
// armcpu_sleep_stats.last_reason (ArmCpuSleep.h: ArmcpuWakeSource, ArmcpuWakeTimer, ArmcpuWakeStorm).
#define SHENG_SLEEP_ARMCPU_SOURCE 1u
#define SHENG_SLEEP_ARMCPU_TIMER 2u
#define SHENG_SLEEP_ARMCPU_STORM 3u

enum sheng_wake_source {ShengWakeNone, ShengWakeLid, ShengWakePower};

static inline int sheng_sleep_pin_usable(uint32_t gpio)
{
    return gpio < SHENG_SLEEP_GPIO_COUNT &&
           !(gpio >= SHENG_SLEEP_RESERVED_FIRST && gpio < SHENG_SLEEP_RESERVED_FIRST + SHENG_SLEEP_RESERVED_COUNT);
}

// The INTR_CFG values while asleep: the enable off on every pin that interrupts the application processor, except the lid's, which is
// left as it is (sheng_sleep_lid_cfg sets it). Pins routed to another processor are that processor's and stay as they are.
static inline void sheng_sleep_tlmm_keep(const uint32_t cfg[SHENG_SLEEP_GPIO_COUNT], uint32_t out[SHENG_SLEEP_GPIO_COUNT])
{
    for (uint32_t i = 0; i < SHENG_SLEEP_GPIO_COUNT; ++i) {
        const int ours = i != SHENG_SLEEP_LID_GPIO && SHENG_SLEEP_INTR_TARGET(cfg[i]) == SHENG_SLEEP_TARGET_AP;
        out[i] = ours ? cfg[i] & ~SHENG_SLEEP_INTR_ENABLE : cfg[i];
    }
}

// Clear the lid pin's latched status before every sleep wait.
static inline int sheng_sleep_clear_lid_status(int closed) {(void)closed; return 1;}

// The lid pin's INTR_CFG while asleep: level high and enabled when the lid was closed as the sleep began, else unchanged.
static inline uint32_t sheng_sleep_lid_cfg(uint32_t cfg, int closed_when_sleep_began)
{
    if (!closed_when_sleep_began) return cfg;
    return (cfg & ~SHENG_SLEEP_INTR_DETECTION) | SHENG_SLEEP_INTR_POLARITY | SHENG_SLEEP_INTR_ENABLE;
}

// The lid pin's IO register: bit 0 the level, high when open.
static inline int sheng_sleep_lid_wakes(uint32_t lid_io) {return (lid_io & 1u) != 0;}

static inline int sheng_sleep_power_wakes(uint8_t rt_sts, uint32_t latched)
{
    return ((rt_sts | latched) & SHENG_SLEEP_POWER_BIT) != 0;
}

// The power state the buttons thread reports. While *pending (the press woke the system), the press and its release are dropped; the
// first look at a released key ends it.
static inline int sheng_sleep_swallow(int *pending, int pressed)
{
    if (!*pending) return pressed;
    if (!pressed) *pending = 0;
    return 0;
}

// For the wake log line: a source the board accepted, else the wake-after timer, a storm (a line kept firing and nothing was left to
// wake the system), or nothing (a sleep that did not wait).
static inline const char *sheng_sleep_woke_by(uint32_t armcpu_reason, int source)
{
    if (source == ShengWakeLid) return "lid";
    if (source == ShengWakePower) return "power";
    if (armcpu_reason == SHENG_SLEEP_ARMCPU_TIMER) return "timer";
    return armcpu_reason == SHENG_SLEEP_ARMCPU_STORM ? "storm" : "nothing";
}

/* ---- Parameterized multi-range TLMM sleep/observe layer (SM8475 liuqin & SM8550 sheng) ---- */
#define SS_TLMM_STRIDE          0x1000u
#define SS_REG_CFG              0x0u
#define SS_REG_IO               0x4u
#define SS_REG_INTR_CFG         0x8u
#define SS_REG_INTR_STATUS      0xCu

#define SS_INTR_ENABLE          SHENG_SLEEP_INTR_ENABLE
#define SS_INTR_TARGET_SHIFT    5u
#define SS_INTR_TARGET_MASK     (7u << SS_INTR_TARGET_SHIFT)
#define SS_INTR_TARGET_KPSS     SHENG_SLEEP_TARGET_AP

#define SS_GPIO_NONE            (-1)
#define SS_MAX_RANGES           4u
#define SS_MAX_HALL             2u
#define SS_MAX_GPIO             256u

typedef struct { uint16_t first, last; } ss_range_t; /* inclusive */

typedef struct {
    const char *name;
    uint64_t    tlmm_base;
    uint64_t    tlmm_size;
    uint32_t    tlmm_intid;          /* GIC INTID of TLMM summary IRQ */
    uint32_t    spmi_intid;          /* GIC INTID of SPMI arbiter IRQ */
    uint16_t    ngpio;
    uint8_t     nranges;
    ss_range_t  reserved[SS_MAX_RANGES];
    int16_t     hall_gpio[SS_MAX_HALL]; /* SS_GPIO_NONE = absent */
} ss_platform_t;

static inline const ss_platform_t *ss_platform_sheng(void)
{
    static const ss_platform_t p = {
        "sheng-sm8550", 0x0f100000ull, 0x300000ull,
        SHENG_SLEEP_LID_INTID, SHENG_SLEEP_POWER_INTID,
        210u, 1u, { { 36u, 39u } }, { 171, SS_GPIO_NONE }
    };
    return &p;
}

/* Verified from live Android FDT (/sys/firmware/fdt) & active liuqin drivers (TouchBoard.h, ButtonProbe.cpp):
 *   pinctrl@f000000 (qcom,cape-pinctrl): GPIO tile starts at 0x0f100000 (0xf000000 + 0x100000), stride 0x1000
 *   interrupts=<0 0xd0 4> (SPI 208 / INTID 240)
 *   qcom,gpios-reserved = <28 29 30 31 36 37 38 39> (TWO disjoint ranges; accessing any aborts)
 *   qcom,spmi@c42d000: interrupts-extended=<&pdc 1 4>, PDC base 0x1e0 -> SPI 481 (INTID 513)
 *   hall_n_pin = GPIO 10, hall_s_pin = GPIO 23. */
static inline const ss_platform_t *ss_platform_liuqin(void)
{
    static const ss_platform_t p = {
        "liuqin-sm8475", 0x0f100000ull, 0x300000ull,
        240u, 513u,
        210u, 2u,
        { { 28u, 31u }, { 36u, 39u } },
        { 10, 23 }
    };
    return &p;
}

static inline bool ss_pin_usable(const ss_platform_t *p, unsigned pin)
{
    unsigned i;
    if (p == NULL || pin >= p->ngpio || pin >= SS_MAX_GPIO)
        return false;
    for (i = 0; i < p->nranges && i < SS_MAX_RANGES; i++)
        if (pin >= p->reserved[i].first && pin <= p->reserved[i].last)
            return false;
    return true;
}

static inline bool ss_pin_is_hall(const ss_platform_t *p, unsigned pin)
{
    unsigned i;
    if (p == NULL) return false;
    for (i = 0; i < SS_MAX_HALL; i++)
        if (p->hall_gpio[i] != SS_GPIO_NONE && (int)pin == p->hall_gpio[i])
            return true;
    return false;
}

typedef struct {
    void     *ctx;
    uint32_t (*rd)(void *ctx, uint32_t off);
    void     (*wr)(void *ctx, uint32_t off, uint32_t val);
} ss_mmio_t;

#define SS_F_OBSERVE    (1u << 0)   /* liuqin-sleep-obs=1: never write hardware */
#define SS_F_HALL_WAKE  (1u << 1)   /* keep hall pins armed across sleep */

typedef struct {
    const ss_platform_t *plat;
    ss_mmio_t  io;
    uint32_t   flags;
    uint32_t   writes_blocked;
    uint32_t   saved[SS_MAX_GPIO];
    uint8_t    masked[SS_MAX_GPIO / 8u];
} ss_ctx_t;

static inline void ss_init(ss_ctx_t *c, const ss_platform_t *p, ss_mmio_t io, uint32_t flags)
{
    size_t i;
    c->plat = p;
    c->io = io;
    c->flags = flags;
    c->writes_blocked = 0;
    for (i = 0; i < SS_MAX_GPIO; i++) c->saved[i] = 0;
    for (i = 0; i < sizeof(c->masked); i++) c->masked[i] = 0;
}

static inline uint32_t ss_off(unsigned pin, uint32_t reg)
{
    return (uint32_t)pin * SS_TLMM_STRIDE + reg;
}

static inline bool ss_rd(ss_ctx_t *c, unsigned pin, uint32_t reg, uint32_t *v)
{
    if (!ss_pin_usable(c->plat, pin)) return false;
    *v = c->io.rd(c->io.ctx, ss_off(pin, reg));
    return true;
}

static inline void ss_wr(ss_ctx_t *c, unsigned pin, uint32_t reg, uint32_t v)
{
    if (!ss_pin_usable(c->plat, pin)) return;
    if (c->flags & SS_F_OBSERVE) { c->writes_blocked++; return; }
    c->io.wr(c->io.ctx, ss_off(pin, reg), v);
}

static inline bool ss_is_masked(const ss_ctx_t *c, unsigned pin)
{
    return (c->masked[pin >> 3] >> (pin & 7u)) & 1u;
}

static inline unsigned ss_sleep_mask(ss_ctx_t *c)
{
    unsigned pin, n = 0;
    for (pin = 0; pin < c->plat->ngpio && pin < SS_MAX_GPIO; pin++) {
        uint32_t v, tgt;
        if (!ss_rd(c, pin, SS_REG_INTR_CFG, &v)) continue;
        tgt = (v & SS_INTR_TARGET_MASK) >> SS_INTR_TARGET_SHIFT;
        if (tgt != SS_INTR_TARGET_KPSS || !(v & SS_INTR_ENABLE)) continue;
        if ((c->flags & SS_F_HALL_WAKE) && ss_pin_is_hall(c->plat, pin)) continue;
        c->saved[pin] = v;
        c->masked[pin >> 3] |= (uint8_t)(1u << (pin & 7u));
        ss_wr(c, pin, SS_REG_INTR_CFG, v & ~SS_INTR_ENABLE);
        n++;
    }
    return n;
}

static inline unsigned ss_wake_restore(ss_ctx_t *c)
{
    unsigned pin, n = 0;
    for (pin = 0; pin < c->plat->ngpio && pin < SS_MAX_GPIO; pin++) {
        if (!ss_is_masked(c, pin)) continue;
        ss_wr(c, pin, SS_REG_INTR_CFG, c->saved[pin]);
        c->masked[pin >> 3] &= (uint8_t)~(1u << (pin & 7u));
        n++;
    }
    return n;
}

#endif
