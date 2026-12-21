import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import app_health_checker as hc


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/slow":
            time.sleep(1)
        code = {"/ok": 200, "/slow": 200, "/err": 500, "/missing": 404}.get(self.path, 200)
        self.send_response(code)
        self.end_headers()
        self.wfile.write(b"hello")

    def log_message(self, *args):
        pass


@pytest.fixture(scope="module")
def base():
    srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    yield f"http://127.0.0.1:{srv.server_address[1]}"
    srv.shutdown()


def closed_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def test_parse_expected():
    assert hc.parse_expected("200") == {200}
    assert hc.parse_expected("200-202,301") == {200, 201, 202, 301}


@pytest.mark.parametrize("path,up", [("/ok", True), ("/err", False), ("/missing", False)])
def test_status_codes(base, path, up):
    assert hc.main([base + path, "--retries", "0"]) == (0 if up else 1)


def test_timeout_is_down(base):
    assert hc.main([base + "/slow", "--timeout", "0.2", "--retries", "0"]) == 1


def test_connection_refused_is_down():
    assert hc.main([f"http://127.0.0.1:{closed_port()}/", "--retries", "0"]) == 1


def test_custom_expect(base):
    assert hc.main([base + "/missing", "--expect", "404", "--retries", "0"]) == 0


def test_watch_mode_reports_uptime(base, capsys):
    assert hc.main([base + "/ok", "--interval", "0.01", "--count", "3"]) == 0
    assert "100.00%" in capsys.readouterr().out


def test_no_urls_is_usage_error():
    assert hc.main([]) == 2
