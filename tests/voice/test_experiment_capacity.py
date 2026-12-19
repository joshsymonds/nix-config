"""Offline speech capacity checks against the selected deployment package."""
from contextlib import redirect_stderr, redirect_stdout
import importlib.util
import io
import json
import os
from pathlib import Path
import unittest
from unittest.mock import call, patch

spec = importlib.util.spec_from_file_location(
    "capacity_checker", Path(os.environ["CHECKER"]) / "voice_experiment/preflight.py")
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)

KEY = b"synthetic-private-speech-key"
VOICE = "sEvGe9OwdHzYMnAxOHZM"
VOICE_PATH = "/v1/voices/" + VOICE
ACCOUNT = "/v1/user/subscription"
CREATOR = {"tier": "creator", "status": "active", "billing_address": "private-billing-marker"}


def response(data, status=200, current=None, maximum=None):
    reply = io.BytesIO(data if isinstance(data, bytes) else json.dumps(data).encode())
    reply.status = status
    reply.getheader = {"current-concurrent-requests": current,
                       "maximum-concurrent-requests": maximum}.get
    return reply


def voice(**kwargs):
    return response({"voice_id": VOICE}, **kwargs)


class Capacity(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(checker.SPEAKERS, {"living-room": {}}, clear=True))

    def verify(self, *responses, key=KEY):
        output = io.StringIO()
        release = dict(enable=False, config="a"*40, mentat="b"*40)

        def observations(release, probe, values):
            return checker.provider(key) if probe else {}

        with (patch.object(checker.http.client, "HTTPSConnection") as https,
              patch.object(checker.sys, "argv", ["voice-deployment", "verify"]),
              patch.object(checker, "read", return_value=release),
              patch.object(checker, "status", observations),
              redirect_stdout(output), redirect_stderr(output)):
            https.return_value.getresponse.side_effect = responses
            code = checker.command()
        paths = [VOICE_PATH, ACCOUNT][:len(responses)]
        self.assertEqual(https.call_args_list, [call("api.elevenlabs.io", timeout=5)] * len(paths))
        self.assertEqual(https.return_value.request.call_args_list,
                         [call("GET", path, headers={"xi-api-key": KEY}) for path in paths])
        self.assertEqual(https.return_value.close.call_count, len(paths))
        return code, output.getvalue()

    def test_provider_subscription_without_headers(self):
        code, output = self.verify(voice(), response(CREATOR))
        self.assertEqual(code, 0)
        self.assertIn("provider ok", output)
        self.assertIn("entitlement ok", output)
        self.assertIn("concurrency unknown", output)
        self.assertNotIn("concurrency ok", output)

    def test_provider_header_headroom(self):
        for current, maximum in (("1", "3"), ("0", "2"), ("1", "2"), ("3", "2"),
                                 ("1", None), (None, "3"), ("", ""), ("-1", "1"),
                                 ("+1", "3"), ("0", "3.5"), ("1", "3, 4")):
            with self.subTest(current=current, maximum=maximum):
                code, output = self.verify(voice(current=current, maximum=maximum))
                sufficient = (current, maximum) in (("1", "3"), ("0", "2"))
                self.assertEqual(code, 0 if sufficient else 1)
                self.assertIn("concurrency ok" if sufficient else "concurrency mismatch", output)
                self.assertNotIn("entitlement", output)

    def test_phone_and_multiple_speakers_require_full_headroom(self):
        checker.SPEAKERS["kitchen"] = {}
        for free in (2, 3):
            code, output = self.verify(voice(current=str(5 - free), maximum="5"))
            self.assertEqual(code, 0 if free == 3 else 1)
            self.assertIn("speech slots required 3", output)
        for field in ("tts_concurrency_limit", "realtime_stt_concurrency_limit"):
            code, _ = self.verify(voice(), response({**CREATOR, field: 2}))
            self.assertEqual(code, 1)
        code, output = self.verify(voice(), response(CREATOR))
        self.assertEqual(code, 0)
        self.assertIn("concurrency unknown", output)
        checker.SPEAKERS.update({name: {} for name in ("office", "bedroom", "den")})
        self.assertEqual(self.verify(voice(), response(CREATOR))[0], 1)

    def test_provider_rejects_unusable_subscription(self):
        for account in (TimeoutError(), response(CREATOR, 403), response(CREATOR, 429), response(b"{"), response([]),
                        response(b'{"tier":"creator","status":"off","status":"active"}'),
                        response(b'{"tier":"creator","status":"active","limit":NaN}'),
                        response({}), response(dict(CREATOR, status="canceled")),
                        response(dict(CREATOR, tier="unknown")), response(dict(CREATOR, tier=None)),
                        response(dict(CREATOR, max_concurrent_requests=1)),
                        response(dict(CREATOR, realtime_stt_concurrency_limit=1)),
                        response(dict(CREATOR, concurrency_limit="5")),
                        response(dict(CREATOR, tier=[])),
                        response(CREATOR, current="4", maximum="5")):
            self.assertEqual(self.verify(voice(), account)[0], 1)
        self.assertEqual(self.verify(voice(status=429))[0], 1)
        self.assertEqual(self.verify(response({"voice_id": "different"}))[0], 1)
        self.assertEqual(self.verify(key=b"placeholder-speech-key")[0], 1)

    def test_provider_metadata_privacy(self):
        for replies, expected in (
                ((voice(status=302),), 1),
                ((voice(), response(CREATOR, 307)), 1),
                ((voice(), response(json.dumps(CREATOR).encode() + b" " * (1 << 20))), 1),
                ((voice(), OSError("private-billing-marker " + KEY.decode())), 1),
                ((voice(), response(CREATOR)), 0)):
            code, output = self.verify(*replies)
            self.assertEqual(code, expected)
            for private in (KEY.decode(), "private-billing-marker", "creator", "billing_address"):
                self.assertNotIn(private, output.lower())
