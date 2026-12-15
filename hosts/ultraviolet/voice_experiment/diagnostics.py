from .report_contract import Recorder


def collector() -> Recorder:
    raise PermissionError("collection disabled")
