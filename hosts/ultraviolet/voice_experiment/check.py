from .report_contract import Check, Outcome, Report


def assess(check: Check, report: Report, now_s: int) -> Outcome:
    if check not in ("R8", "experimental-R10"):
        raise ValueError("unknown check")
    return "pending"
