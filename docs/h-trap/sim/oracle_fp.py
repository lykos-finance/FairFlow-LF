"""How often does the Chainlink signal fine an ordinary trader?

Market: log random walk, 1 s steps. Chainlink feed: new answer when the market is >= 0.5% off
the last one or 1 h passed, landing LAG seconds later at the price seen at the trigger.
Pool: arbitrageurs keep it within BAND of the market; an arb that moves the pool toward a
feed it is already >= THR away from pays the 1% fine, so it only trades past BAND + 1%.
Retail: random direction; fined when the pool is >= THR off the feed and the trade moves it
toward the feed (the module's _oracleArb with a non-dust trade).
"""
import math, random

def run(sigma_year, thr, lag=12, band=0.0015, days=3, step=3, retail_every=60, dev=0.005, hb=3600, seed=1):
    rnd = random.Random(seed)
    n = days * 86400 // step
    sd = sigma_year * math.sqrt(step / (365 * 86400))
    ldev, lthr = math.log1p(dev), math.log1p(thr)
    m = 0.0; feed = 0.0; pool = 0.0; last = 0; pending = None
    fined = total = 0
    p_retail = step / retail_every
    for k in range(n):
        t = k * step
        m += rnd.gauss(0, sd)
        if pending is not None and t >= pending[0]:
            feed = pending[1]; last = t; pending = None
        if pending is None and (abs(m - feed) >= ldev or t - last >= hb):
            pending = (t + lag, m)
        d = pool - m
        if abs(d) > band:
            sgn = 1 if d > 0 else -1
            target = m + sgn * band
            toward = abs(target - feed) < abs(pool - feed)
            if toward and abs(pool - feed) >= lthr:
                if abs(d) > band + 0.01:
                    pool = m + sgn * (band + 0.01)
            else:
                pool = target
        if rnd.random() < p_retail:
            total += 1
            off = pool - feed
            if abs(off) >= lthr:
                buy = rnd.random() < 0.5
                if (off < 0 and buy) or (off > 0 and not buy):
                    fined += 1
    return fined / total

if __name__ == "__main__":
    print("sigma/yr  thr   lag   fined share of retail swaps")
    for sigma in (0.5, 0.8, 1.2):
        for thr in (0.005, 0.01, 0.02):
            for lag in (12, 60):
                r = sum(run(sigma, thr, lag=lag, seed=k) for k in range(2)) / 2
                print(f"{sigma:5.0%}   {thr:5.1%}  {lag:3d}s  {r:7.2%}")
