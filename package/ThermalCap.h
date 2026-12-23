// SPDX-License-Identifier: BSD-2-Clause-Patent
#ifndef LIUQIN_THERMAL_CAP_H
#define LIUQIN_THERMAL_CAP_H
#include <stdint.h>

/* Closed-loop thermal cap for liuqin (v8, default off: boot-arg `thermal-cap=1`).
 * Pure state machine: no MMIO, no kernel API, no allocation, so a host test can run the same code.
 * Independent implementation modelled on the behaviour zizhan documents for ZizhanThermalPolicy.h (SM8475):
 *   - a reading at or above the clamp raises the cap by THERMAL_CAP_STEP levels, at most once per THERMAL_CAP_UP_MS;
 *   - a reading THERMAL_CAP_CRITICAL_MC above the clamp jumps straight to the lowest level;
 *   - release lowers the cap one level after THERMAL_CAP_RELEASE_MS of uninterrupted readings below the release threshold;
 *   - a missing reading (INT32_MIN) never counts as cold, so it can block release but never releases.
 * Levels: 0 = no cap .. THERMAL_CAP_LEVELS = the domain's lowest frequency. */
enum {
  THERMAL_CAP_LEVELS = 20,
  THERMAL_CAP_STEP = 4,
  THERMAL_CAP_UP_MS = 1000,
  THERMAL_CAP_RELEASE_MS = 3000,
  THERMAL_CAP_CRITICAL_MC = 10000
};

typedef struct { int32_t clamp_mc, release_mc; } thermal_cap_trip;
typedef struct { uint8_t level, cold, up_seen; uint64_t cold_since_ms, last_up_ms; } thermal_cap_axis;

static inline void thermal_cap_step(thermal_cap_axis *a, const thermal_cap_trip *t, int32_t mc, uint64_t now_ms) {
  if (!a || !t) return;
  if (mc == INT32_MIN) { a->cold = 0; return; }
  if (mc >= t->clamp_mc + THERMAL_CAP_CRITICAL_MC) { a->level = THERMAL_CAP_LEVELS; a->cold = 0; a->up_seen = 1; a->last_up_ms = now_ms; return; }
  if (mc >= t->clamp_mc) {
    a->cold = 0;
    if (a->up_seen && now_ms - a->last_up_ms < THERMAL_CAP_UP_MS) return;
    const unsigned l = (unsigned)a->level + THERMAL_CAP_STEP;
    a->level = (uint8_t)(l > THERMAL_CAP_LEVELS ? THERMAL_CAP_LEVELS : l);
    a->up_seen = 1; a->last_up_ms = now_ms;
    return;
  }
  if (mc >= t->release_mc || !a->level) { a->cold = 0; return; }
  if (!a->cold) { a->cold = 1; a->cold_since_ms = now_ms; return; }
  if (now_ms - a->cold_since_ms >= THERMAL_CAP_RELEASE_MS) { a->level--; a->cold_since_ms = now_ms; }
}

/* Highest allowed index into an ascending list of `count` levels under cap `level` (level 0: count - 1, the top). */
static inline unsigned thermal_cap_top(unsigned level, unsigned count) {
  if (count < 2) return count ? count - 1 : 0;
  if (level > THERMAL_CAP_LEVELS) level = THERMAL_CAP_LEVELS;
  return (count - 1) - (level * (count - 1) + THERMAL_CAP_LEVELS / 2) / THERMAL_CAP_LEVELS;
}
#endif
