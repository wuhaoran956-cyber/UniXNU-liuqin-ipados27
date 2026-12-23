#include <assert.h>
#include <stdio.h>
#include <stdint.h>
#include "../ThermalCap.h"

static const thermal_cap_trip TRIP = { 50000, 40000 };

static thermal_cap_axis fresh_axis(void) {
  thermal_cap_axis a;
  a.level = 0;
  a.cold = 0;
  a.up_seen = 0;
  a.cold_since_ms = 0;
  a.last_up_ms = 0;
  return a;
}

int main(void) {
  thermal_cap_axis a;

  /* 1) initial level=0 stays 0 below clamp */
  a = fresh_axis();
  thermal_cap_step(&a, &TRIP, 0, 0);
  assert(a.level == 0);
  thermal_cap_step(&a, &TRIP, 39999, 100);
  assert(a.level == 0);
  thermal_cap_step(&a, &TRIP, 49999, 200);
  assert(a.level == 0);
  thermal_cap_step(&a, &TRIP, 30000, 10000);
  assert(a.level == 0);

  /* 2) stepping up by THERMAL_CAP_STEP at clamp_mc, rate-limited by
   *    THERMAL_CAP_UP_MS, capping at THERMAL_CAP_LEVELS */
  a = fresh_axis();
  thermal_cap_step(&a, &TRIP, 50000, 0);
  assert(a.level == 4);
  assert(a.up_seen == 1);
  assert(a.last_up_ms == 0);
  thermal_cap_step(&a, &TRIP, 55000, 999);          /* 999 < 1000: rate limited */
  assert(a.level == 4);
  thermal_cap_step(&a, &TRIP, 50000, 1000);         /* exactly 1000ms elapsed */
  assert(a.level == 8);
  assert(a.last_up_ms == 1000);
  thermal_cap_step(&a, &TRIP, 50000, 1500);         /* 500 < 1000: rate limited */
  assert(a.level == 8);
  thermal_cap_step(&a, &TRIP, 50000, 2000);
  assert(a.level == 12);
  thermal_cap_step(&a, &TRIP, 50000, 3000);
  assert(a.level == 16);
  thermal_cap_step(&a, &TRIP, 50000, 4000);
  assert(a.level == 20);
  thermal_cap_step(&a, &TRIP, 50000, 5000);         /* stays capped */
  assert(a.level == 20);
  thermal_cap_step(&a, &TRIP, 50000, 9000);
  assert(a.level == 20);

  /* 3) critical jump (>= clamp_mc + 10000) straight to level 20 */
  a = fresh_axis();
  thermal_cap_step(&a, &TRIP, 59999, 100);          /* one below critical: normal step */
  assert(a.level == 4);
  a = fresh_axis();
  thermal_cap_step(&a, &TRIP, 60000, 100);          /* exactly critical */
  assert(a.level == 20);
  assert(a.cold == 0);
  assert(a.up_seen == 1);
  assert(a.last_up_ms == 100);
  a = fresh_axis();
  thermal_cap_step(&a, &TRIP, 50000, 0);            /* level 4 */
  thermal_cap_step(&a, &TRIP, 50000, 500);          /* rate-limited, stays 4 */
  assert(a.level == 4);
  thermal_cap_step(&a, &TRIP, 60000, 500);          /* critical ignores rate limit */
  assert(a.level == 20);
  a = fresh_axis();
  thermal_cap_step(&a, &TRIP, 90000, 100);          /* far above critical */
  assert(a.level == 20);

  /* 4) hysteresis between release_mc and clamp_mc neither raises nor releases */
  a = fresh_axis();
  thermal_cap_step(&a, &TRIP, 50000, 0);
  thermal_cap_step(&a, &TRIP, 50000, 1000);
  assert(a.level == 8);
  thermal_cap_step(&a, &TRIP, 40000, 2000);         /* at release_mc: not below */
  assert(a.level == 8);
  assert(a.cold == 0);
  thermal_cap_step(&a, &TRIP, 45000, 5000);         /* in hysteresis band */
  assert(a.level == 8);
  assert(a.cold == 0);
  thermal_cap_step(&a, &TRIP, 49999, 9000);         /* just below clamp */
  assert(a.level == 8);
  assert(a.cold == 0);
  thermal_cap_step(&a, &TRIP, 40000, 12000);        /* still no release */
  assert(a.level == 8);
  assert(a.cold == 0);

  /* 5) release requires uninterrupted THERMAL_CAP_RELEASE_MS below
   *    release_mc and drops by 1 per 3000ms */
  a = fresh_axis();
  thermal_cap_step(&a, &TRIP, 50000, 0);
  thermal_cap_step(&a, &TRIP, 50000, 1000);
  assert(a.level == 8);
  thermal_cap_step(&a, &TRIP, 39999, 2000);         /* start cold timer */
  assert(a.level == 8);
  assert(a.cold == 1);
  assert(a.cold_since_ms == 2000);
  thermal_cap_step(&a, &TRIP, 39999, 4999);         /* 2999 < 3000 */
  assert(a.level == 8);
  thermal_cap_step(&a, &TRIP, 39999, 5000);         /* 3000ms reached */
  assert(a.level == 7);
  assert(a.cold == 1);
  assert(a.cold_since_ms == 5000);
  thermal_cap_step(&a, &TRIP, 30000, 7999);         /* 2999 < 3000 */
  assert(a.level == 7);
  thermal_cap_step(&a, &TRIP, 30000, 8000);         /* 3000ms reached */
  assert(a.level == 6);
  assert(a.cold_since_ms == 8000);
  thermal_cap_step(&a, &TRIP, 45000, 9000);         /* interruption clears cold */
  assert(a.level == 6);
  assert(a.cold == 0);
  thermal_cap_step(&a, &TRIP, 30000, 10000);        /* fresh cold timer */
  assert(a.level == 6);
  assert(a.cold == 1);
  assert(a.cold_since_ms == 10000);
  thermal_cap_step(&a, &TRIP, 30000, 12999);        /* 2999 < 3000 */
  assert(a.level == 6);
  thermal_cap_step(&a, &TRIP, 30000, 13000);        /* 3000ms reached */
  assert(a.level == 5);
  assert(a.cold_since_ms == 13000);
  /* at level 0 nothing to release */
  a.level = 0;
  a.cold = 1;
  thermal_cap_step(&a, &TRIP, 30000, 20000);
  assert(a.level == 0);
  assert(a.cold == 0);

  /* 6) INT32_MIN missing reading clears cold timer and never releases */
  a = fresh_axis();
  thermal_cap_step(&a, &TRIP, 50000, 0);
  thermal_cap_step(&a, &TRIP, 50000, 1000);
  assert(a.level == 8);
  thermal_cap_step(&a, &TRIP, 30000, 2000);         /* start cold timer */
  assert(a.cold == 1);
  assert(a.cold_since_ms == 2000);
  thermal_cap_step(&a, &TRIP, INT32_MIN, 10000);    /* clears timer */
  assert(a.level == 8);
  assert(a.cold == 0);
  thermal_cap_step(&a, &TRIP, INT32_MIN, 50000);    /* still never releases */
  assert(a.level == 8);
  assert(a.cold == 0);
  thermal_cap_step(&a, &TRIP, INT32_MIN, 90000);
  assert(a.level == 8);
  thermal_cap_step(&a, &TRIP, 30000, 100000);       /* fresh timer needed */
  assert(a.level == 8);
  assert(a.cold == 1);
  assert(a.cold_since_ms == 100000);
  thermal_cap_step(&a, &TRIP, 30000, 102999);
  assert(a.level == 8);
  thermal_cap_step(&a, &TRIP, 30000, 103000);
  assert(a.level == 7);

  /* 7) thermal_cap_top() boundary values */
  assert(thermal_cap_top(0, 0) == 0);
  assert(thermal_cap_top(1, 0) == 0);
  assert(thermal_cap_top(10, 0) == 0);
  assert(thermal_cap_top(20, 0) == 0);
  assert(thermal_cap_top(25, 0) == 0);

  assert(thermal_cap_top(0, 1) == 0);
  assert(thermal_cap_top(1, 1) == 0);
  assert(thermal_cap_top(10, 1) == 0);
  assert(thermal_cap_top(20, 1) == 0);
  assert(thermal_cap_top(25, 1) == 0);

  assert(thermal_cap_top(0, 13) == 12);
  assert(thermal_cap_top(1, 13) == 11);
  assert(thermal_cap_top(10, 13) == 6);
  assert(thermal_cap_top(20, 13) == 0);
  assert(thermal_cap_top(25, 13) == 0);

  assert(thermal_cap_top(0, 20) == 19);
  assert(thermal_cap_top(1, 20) == 18);
  assert(thermal_cap_top(10, 20) == 9);
  assert(thermal_cap_top(20, 20) == 0);
  assert(thermal_cap_top(25, 20) == 0);

  printf("thermal_cap_host: PASS\n");
  return 0;
}