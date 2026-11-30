"""Pure calculations the collector stores per lap: corner times and lap traces."""
import corners

BARCELONA = 4


def fake_lap(length=4675, step=5.0):
    """One clean lap: brakes 100 m before every corner, slowest at the apex, full throttle after it."""
    apexes = [a for (_lab, a, *_rest) in corners.corner_layout(BARCELONA, length)]
    out, t = [], 0.0
    d = 0.0
    while d <= length:
        near = min((abs(d - a), a) for a in apexes)
        dist, apex = near
        braking = 0 < apex - d < 100
        speed = 300 - 200 * max(0.0, 1 - dist / 150)
        out.append((d, t, speed, 0.0 if braking else 1.0, 0.8 if braking else 0.0))
        t += step / (speed / 3.6) * 1000
        d += step
    return out


def test_corner_layout_scales_to_game_length():
    a = corners.corner_layout(BARCELONA, 4675)
    b = corners.corner_layout(BARCELONA, 4675 * 2)
    assert len(a) == len(b) == 16
    assert abs(b[0][1] - 2 * a[0][1]) < 1e-6               # apex distance scales with the lap length
    for _lab, apex, z0, z1, *_ in a:
        assert z0 <= apex <= z1                            # the apex lies inside its corner zone


def test_corner_stats_on_a_clean_lap():
    stats = corners.corner_stats(fake_lap(), BARCELONA, 4675)
    assert [c["corner"] for c in stats] == [f"T{i}" for i in range(1, 17)]
    for c in stats:
        assert c["time"] > 0
        assert c["min"] <= c["entry"] and c["min"] <= c["exit"]
        assert c["brake"] is not None and 0 < c["brake"] <= 120    # braked shortly before the apex


def test_incomplete_lap_gives_nothing():
    half = [s for s in fake_lap() if s[0] < 2000]
    assert corners.corner_stats(half, BARCELONA, 4675) == []
    assert corners.lap_trace(half, 4675) is None


def test_flashback_is_cleaned():
    lap = fake_lap()
    rewind = lap[:300] + lap[250:]                          # distance jumps back: a flashback
    assert corners.clean_samples(rewind) == corners.clean_samples(lap)


def test_lap_trace_every_two_metres():
    t = corners.lap_trace(fake_lap(), 4675)
    assert t["step"] == 2.0
    assert len(t["speed"]) == 4675 // 2 + 1
    assert t["time"] == sorted(t["time"])                   # time only goes up during a lap
