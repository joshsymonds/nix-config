"""Convert bracketed sample indices from one local acoustic observation."""
from dataclasses import replace

from .report_contract import Measurement


def observe(timing, *, clock, group, hz, start, onset, stop, error_us):
    """Intervals include observer ambiguity. error_us adds calibration/drift."""
    if (clock not in ("phone", "device") or type(hz) is not int
            or not 8000 <= hz <= 192000 or type(error_us) is not int
            or error_us < 0 or type(group) is not int or group < 1):
        raise ValueError("unknown acoustic reference")

    def bracket(bounds):
        lo, hi = bounds
        if not all(type(x) is int for x in bounds) or not 0 <= lo <= hi <= hz * 120:
            raise ValueError("invalid sample bracket")
        left = lo * 1000000 // hz
        right = (hi * 1000000 + hz - 1) // hz
        return Measurement((left + right) // 2, clock, group,
                           (right - left + 1) // 2 + error_us)

    return replace(timing, audible_start=bracket(start), onset=None if onset is None else bracket(onset),
                   audible_stop=bracket(stop))


def interval(first, last):
    if (not first or not last or first.clock not in ("phone", "device")
            or (first.clock, first.group) != (last.clock, last.group)
            or first.group == 0 or first.uncertainty_us is None
            or last.uncertainty_us is None):
        return None
    delta = last.us - first.us
    error = first.uncertainty_us + last.uncertainty_us
    return delta - error, delta + error
