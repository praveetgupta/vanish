"""Engine daemon tests — real HTTP requests against a mock-mode server on an
ephemeral port, plus unit tests for the PIN guard and input validation."""
import http.client
import json
import sys
import threading
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import daemon  # noqa: E402


class DaemonCase(unittest.TestCase):
    def setUp(self):
        self.engine = daemon.Engine(mock=True)
        daemon.Handler.engine = self.engine
        self.server = daemon.Server(("127.0.0.1", 0), daemon.Handler,
                                    lan_mode=False, pin="123456")
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)

    # -- helpers -----------------------------------------------------------
    def request(self, method, path, body=None, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        hdrs = {"Content-Type": "application/json"}
        if headers:
            hdrs.update(headers)
        conn.request(method, path,
                     body=json.dumps(body) if body is not None else None,
                     headers=hdrs)
        resp = conn.getresponse()
        raw = resp.read()
        conn.close()
        try:
            payload = json.loads(raw)
        except ValueError:
            payload = raw
        return resp.status, payload, dict(resp.getheaders())

    def get(self, path, headers=None):
        return self.request("GET", path, headers=headers)

    def post(self, path, body=None, headers=None):
        return self.request("POST", path, body=body if body is not None else {},
                            headers=headers)

    # -- basic flow --------------------------------------------------------
    def test_status_is_mock_with_no_session(self):
        code, body, _ = self.get("/api/status")
        self.assertEqual(code, 200)
        self.assertEqual(body["mode"], "mock")
        self.assertIsNone(body["session"])

    def test_spoof_reports_kind_teleport(self):
        code, _, _ = self.post("/api/spoof", {"lat": 48.85, "lon": 2.29})
        self.assertEqual(code, 200)
        _, body, _ = self.get("/api/status")
        self.assertEqual(body["session"]["kind"], "teleport")

    def test_move_reports_kind_joystick(self):
        self.post("/api/spoof", {"lat": 48.85, "lon": 2.29})
        code, _, _ = self.post("/api/move", {"lat": 48.86, "lon": 2.30})
        self.assertEqual(code, 200)
        _, body, _ = self.get("/api/status")
        self.assertEqual(body["session"]["kind"], "joystick")

    def test_route_reports_kind_and_total(self):
        code, _, _ = self.post("/api/route", {"points": [
            {"lat": 48.85, "lon": 2.29, "delay_ms": 50},
            {"lat": 48.86, "lon": 2.30, "delay_ms": 50},
        ]})
        self.assertEqual(code, 200)
        _, body, _ = self.get("/api/status")
        self.assertEqual(body["session"]["kind"], "route")
        self.assertEqual(body["route"]["total"], 2)
        self.post("/api/stop")

    def test_stop_clears_session(self):
        self.post("/api/spoof", {"lat": 48.85, "lon": 2.29})
        code, _, _ = self.post("/api/stop")
        self.assertEqual(code, 200)
        _, body, _ = self.get("/api/status")
        self.assertIsNone(body["session"])

    def test_move_before_spoof_is_400(self):
        code, body, _ = self.post("/api/move", {"lat": 48.86, "lon": 2.30})
        self.assertEqual(code, 400)

    # -- validation --------------------------------------------------------
    def test_bad_coordinates_are_400(self):
        for body in ({"lat": 91, "lon": 0}, {"lat": 0, "lon": 181},
                     {"lat": "NaN" if False else float("nan"), "lon": 0},
                     {"lat": "abc", "lon": 0}, {"lat": 48.85}):
            code, _, _ = self.post("/api/spoof", body)
            self.assertEqual(code, 400, body)

    def test_non_object_body_is_400(self):
        code, _, _ = self.post("/api/spoof", [])
        self.assertEqual(code, 400)
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        conn.request("POST", "/api/spoof", body="not json at all",
                     headers={"Content-Type": "application/json"})
        resp = conn.getresponse()
        resp.read()
        conn.close()
        self.assertEqual(resp.status, 400)

    def test_empty_points_is_400(self):
        code, _, _ = self.post("/api/route", {"points": []})
        self.assertEqual(code, 400)

    # -- auth & browser guards ----------------------------------------------
    def test_pin_in_query_string_authenticates(self):
        code, _, _ = self.post("/api/spoof?pin=x", {"lat": 48.85, "lon": 2.29})
        self.assertEqual(code, 200)

    def test_foreign_origin_is_refused(self):
        code, body, _ = self.get("/api/status",
                                 headers={"Origin": "http://evil.example"})
        self.assertEqual(code, 403)

    def test_nonlocal_host_is_refused(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        conn.request("GET", "/api/status",
                     headers={"Host": "evil.example:8799"})
        resp = conn.getresponse()
        resp.read()
        conn.close()
        self.assertEqual(resp.status, 403)

    def test_localhost_host_is_allowed(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        conn.request("GET", "/api/status",
                     headers={"Host": f"localhost:{self.port}"})
        resp = conn.getresponse()
        resp.read()
        conn.close()
        self.assertEqual(resp.status, 200)

    def test_no_cors_headers_anywhere(self):
        for method, path in (("GET", "/api/status"), ("POST", "/api/spoof")):
            _, _, headers = self.request(method, path,
                                         body={"lat": 1, "lon": 1}
                                         if method == "POST" else None)
            self.assertNotIn("Access-Control-Allow-Origin", headers)
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        conn.request("OPTIONS", "/api/status")
        resp = conn.getresponse()
        resp.read()
        hdrs = dict(resp.getheaders())
        conn.close()
        self.assertEqual(resp.status, 204)
        self.assertNotIn("Access-Control-Allow-Origin", hdrs)

    # -- status semantics --------------------------------------------------
    def test_device_is_none_not_empty_object(self):
        self.engine.device = None
        _, body, _ = self.get("/api/status")
        self.assertIsNone(body["device"])

    def test_error_stays_visible_for_10_seconds(self):
        self.engine._on_route_error("route playback failed")
        _, first, _ = self.get("/api/status")
        _, second, _ = self.get("/api/status")
        self.assertEqual(first["hint"], "route playback failed")
        self.assertEqual(second["hint"], "route playback failed")
        base = self.engine.clock()
        self.engine.clock = lambda: base + 11
        _, third, _ = self.get("/api/status")
        self.assertNotEqual(third["hint"], "route playback failed")


class FakeClock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now


class AuthorizeTests(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock()
        self.guard = daemon.PinGuard(clock=self.clock)

    def auth(self, lan=True, ip="10.0.0.5", supplied=None):
        return daemon.authorize(lan_mode=lan, client_ip=ip,
                                supplied_pin=supplied, pin="123456",
                                guard=self.guard)

    def test_no_lan_mode_allows_everything(self):
        self.assertEqual(self.auth(lan=False), 200)

    def test_loopback_needs_no_pin(self):
        self.assertEqual(self.auth(ip="127.0.0.1"), 200)

    def test_remote_without_pin_is_403_and_not_a_failure(self):
        self.assertEqual(self.auth(), 403)
        self.assertEqual(len(self.guard._failures), 0)

    def test_remote_with_right_pin_is_200(self):
        self.assertEqual(self.auth(supplied="123456"), 200)

    def test_five_wrong_pins_lock_out_even_the_right_one(self):
        for _ in range(5):
            self.auth(supplied="000000")
        self.assertTrue(self.guard.locked())
        self.assertEqual(self.auth(supplied="123456"), 429)

    def test_lockout_expires(self):
        for _ in range(5):
            self.auth(supplied="000000")
        self.assertEqual(self.auth(supplied="123456"), 429)
        self.clock.now += 61
        self.assertEqual(self.auth(supplied="123456"), 200)


class ServerBindTests(unittest.TestCase):
    """daemon.Server.server_bind must not depend on reverse DNS — HTTPServer's
    default implementation calls socket.getfqdn, which can block for minutes
    on a Mac with a broken resolver."""

    def test_bind_survives_dead_reverse_dns(self):
        with unittest.mock.patch.object(
                daemon.socket, "getfqdn",
                side_effect=OSError("reverse DNS is dead")):
            engine = daemon.Engine(mock=True)
            daemon.Handler.engine = engine
            server = daemon.Server(("127.0.0.1", 0), daemon.Handler,
                                   lan_mode=False, pin="123456")
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            conn = http.client.HTTPConnection(
                "127.0.0.1", server.server_address[1], timeout=5)
            conn.request("GET", "/api/health")
            resp = conn.getresponse()
            resp.read()
            conn.close()
            self.assertEqual(resp.status, 200)
            self.assertEqual(server.server_name, "127.0.0.1")
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)


if __name__ == "__main__":
    unittest.main()
