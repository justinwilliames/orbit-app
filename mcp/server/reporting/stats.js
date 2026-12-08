/**
 * Statistics for lifecycle reporting. Pure functions, no dependencies.
 * The choice of each method is argued in docs/LIFECYCLE-REPORTING.md.
 */

const Z95 = 1.959963984540054;

function logGamma(x) {
  const c = [
    76.18009172947146, -86.50532032941677, 24.01409824083091,
    -1.231739572450155, 0.1208650973866179e-2, -0.5395239384953e-5,
  ];
  let y = x;
  const t = x + 5.5 - (x + 0.5) * Math.log(x + 5.5);
  let s = 1.000000000190015;
  for (const k of c) s += k / ++y;
  return -t + Math.log((2.5066282746310005 * s) / x);
}

/** Regularised incomplete beta, by Lentz's continued fraction. */
function incompleteBeta(x, a, b) {
  if (x <= 0) return 0;
  if (x >= 1) return 1;
  const front = Math.exp(
    logGamma(a + b) - logGamma(a) - logGamma(b) + a * Math.log(x) + b * Math.log(1 - x)
  );
  if (x > (a + 1) / (a + b + 2)) return 1 - incompleteBeta(1 - x, b, a);
  const tiny = 1e-300;
  let c = 1;
  let d = 1 - ((a + b) * x) / (a + 1);
  d = 1 / (Math.abs(d) < tiny ? tiny : d);
  let h = d;
  for (let m = 1; m <= 500; m += 1) {
    const step = (num) => {
      d = 1 + num * d;
      d = 1 / (Math.abs(d) < tiny ? tiny : d);
      c = 1 + num / c;
      if (Math.abs(c) < tiny) c = tiny;
      h *= d * c;
      return d * c;
    };
    step((m * (b - m) * x) / ((a + 2 * m - 1) * (a + 2 * m)));
    const delta = step((-(a + m) * (a + b + m) * x) / ((a + 2 * m) * (a + 2 * m + 1)));
    if (Math.abs(delta - 1) < 1e-14) break;
  }
  return (front * h) / a;
}

/** P(T <= t) for Student's t. */
export function tCdf(t, df) {
  const tail = 0.5 * incompleteBeta(df / (df + t * t), df / 2, 0.5);
  return t >= 0 ? 1 - tail : tail;
}

export function tQuantile(p, df) {
  let lo = -1e4;
  let hi = 1e4;
  for (let i = 0; i < 200; i += 1) {
    const mid = (lo + hi) / 2;
    if (tCdf(mid, df) < p) lo = mid;
    else hi = mid;
  }
  return (lo + hi) / 2;
}

/** Upper tail of the standard normal (complementary error function, Cody-style series). */
export function normalSf(z) {
  // The t distribution with huge df loses precision; use a direct expansion.
  const x = Math.abs(z);
  let tail;
  if (x < 5) {
    let term = x;
    let sum = x;
    for (let i = 1; i < 200; i += 1) {
      term *= (x * x) / (2 * i + 1);
      sum += term;
      if (term < 1e-17 * sum) break;
    }
    tail = 0.5 - sum * Math.exp((-x * x) / 2) / Math.sqrt(2 * Math.PI);
  } else {
    let f = x;
    for (let i = 60; i >= 1; i -= 1) f = x + i / f;
    tail = Math.exp((-x * x) / 2) / Math.sqrt(2 * Math.PI) / f;
  }
  return z >= 0 ? tail : 1 - tail;
}

/** Counts a binomial method can use. */
export function isCountPair(x, n) {
  return Number.isInteger(x) && Number.isInteger(n) && n > 0 && x >= 0 && x <= n;
}

export function wilson(x, n, z = Z95) {
  if (!isCountPair(x, n)) return null;
  const p = x / n;
  const d = 1 + (z * z) / n;
  const mid = (p + (z * z) / (2 * n)) / d;
  const half = (z * Math.sqrt((p * (1 - p)) / n + (z * z) / (4 * n * n))) / d;
  return { low: Math.max(0, mid - half), high: Math.min(1, mid + half) };
}

/** Newcombe's hybrid score interval for p1 - p0. */
export function newcombe(x1, n1, x0, n0) {
  const a = wilson(x1, n1);
  const b = wilson(x0, n0);
  if (!a || !b) return null;
  const p1 = x1 / n1;
  const p0 = x0 / n0;
  const d = p1 - p0;
  return {
    low: d - Math.hypot(p1 - a.low, b.high - p0),
    high: d + Math.hypot(a.high - p1, p0 - b.low),
  };
}

function logChoose(n, k) {
  return logGamma(n + 1) - logGamma(k + 1) - logGamma(n - k + 1);
}

/** One-sided test that arm 1's rate is greater (or less) than arm 0's. */
export function oneSidedP(x1, n1, x0, n0, direction = "greater") {
  if (!isCountPair(x1, n1) || !isCountPair(x0, n0)) return null;
  const pooled = (x1 + x0) / (n1 + n0);
  const smallest = Math.min(n1, n0) * Math.min(pooled, 1 - pooled);
  if (smallest >= 5) {
    const se = Math.sqrt(pooled * (1 - pooled) * (1 / n1 + 1 / n0));
    const z = (x1 / n1 - x0 / n0) / se;
    return { p: normalSf(direction === "less" ? -z : z), method: "pooled two-proportion z" };
  }
  const total = x1 + x0;
  const lo = Math.max(0, total - n0);
  const hi = Math.min(n1, total);
  let p = 0;
  for (let k = lo; k <= hi; k += 1) {
    if (direction === "less" ? k <= x1 : k >= x1) {
      p += Math.exp(logChoose(n1, k) + logChoose(n0, total - k) - logChoose(n1 + n0, total));
    }
  }
  return { p: Math.min(1, p), method: "Fisher's exact" };
}

export function holm(ps) {
  const order = ps.map((p, i) => [p, i]).sort((a, b) => a[0] - b[0]);
  const out = new Array(ps.length);
  let running = 0;
  order.forEach(([p, i], rank) => {
    running = Math.max(running, Math.min(1, p * (ps.length - rank)));
    out[i] = running;
  });
  return out;
}

export function benjaminiHochberg(ps) {
  const order = ps.map((p, i) => [p, i]).sort((a, b) => b[0] - a[0]);
  const out = new Array(ps.length);
  let running = 1;
  order.forEach(([p, i], idx) => {
    running = Math.min(running, (p * ps.length) / (ps.length - idx));
    out[i] = running;
  });
  return out;
}

export const HISTORY_MINIMUMS = Object.freeze({
  periods: 5,
  denominator: 100,
  expected_events: 5,
});

/**
 * Is this period unusual for this step? Quasi-binomial prediction interval.
 * @param {{x:number,n:number}} current
 * @param {Array<{x:number,n:number}>} history
 */
export function againstHistory(current, history, minimums = HISTORY_MINIMUMS) {
  const short = (reason) => ({ status: "not_enough_data", reason });
  if (!isCountPair(current.x, current.n)) {
    return short("the current period has no usable count and denominator");
  }
  const usable = history.filter((h) => isCountPair(h.x, h.n));
  if (usable.length < minimums.periods) {
    return short(`${usable.length} usable earlier periods, ${minimums.periods} needed`);
  }
  const smallestN = Math.min(current.n, ...usable.map((h) => h.n));
  if (smallestN < minimums.denominator) {
    return short(`smallest period denominator is ${smallestN}, ${minimums.denominator} needed`);
  }
  const X = usable.reduce((s, h) => s + h.x, 0);
  const N = usable.reduce((s, h) => s + h.n, 0);
  const p = X / N;
  const expected = smallestN * Math.min(p, 1 - p);
  if (expected < minimums.expected_events) {
    return short(
      `about ${expected.toFixed(1)} events (or non-events) expected in the smallest period, ` +
        `${minimums.expected_events} needed`
    );
  }
  const df = usable.length - 1;
  const chi2 = usable.reduce((s, h) => s + (h.x - h.n * p) ** 2 / (h.n * p * (1 - p)), 0);
  const phi = Math.max(1, chi2 / df);
  const se = Math.sqrt(phi * p * (1 - p) * (1 / current.n + 1 / N));
  const rate = current.x / current.n;
  const t = (rate - p) / se;
  const half = tQuantile(0.975, df) * se;
  return {
    status: "tested",
    current_rate: rate,
    history_rate: p,
    usual_range_95: { low: Math.max(0, p - half), high: Math.min(1, p + half) },
    p_two_sided: 2 * (1 - tCdf(Math.abs(t), df)),
    overdispersion: phi,
    periods: usable.length,
    denominator: current.n,
    history_denominator: N,
  };
}

/** Mann–Kendall with tie correction, plus Theil–Sen slope per period. */
export function trend(values, minimum = 8) {
  const n = values.length;
  if (n < minimum) {
    return { status: "not_enough_data", reason: `${n} usable periods, ${minimum} needed` };
  }
  let s = 0;
  const slopes = [];
  for (let i = 0; i < n; i += 1) {
    for (let j = i + 1; j < n; j += 1) {
      s += Math.sign(values[j] - values[i]);
      slopes.push((values[j] - values[i]) / (j - i));
    }
  }
  const counts = new Map();
  for (const v of values) counts.set(v, (counts.get(v) ?? 0) + 1);
  let variance = n * (n - 1) * (2 * n + 5);
  for (const c of counts.values()) variance -= c * (c - 1) * (2 * c + 5);
  variance /= 18;
  const z = s === 0 || variance === 0 ? 0 : (s - Math.sign(s)) / Math.sqrt(variance);
  slopes.sort((a, b) => a - b);
  const m = slopes.length >> 1;
  return {
    status: "tested",
    s,
    p_two_sided: Math.min(1, 2 * normalSf(Math.abs(z))),
    slope_per_period: slopes.length % 2 ? slopes[m] : (slopes[m - 1] + slopes[m]) / 2,
  };
}
