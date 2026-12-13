"""Tests for scripts/publish-maven-central.sh.

A local stub of the Central Portal Publisher API keeps every request on the
runner: it answers POST /upload with a deployment id and POST /status with a
deploymentState, and it rejects every other method the way the real status
endpoint does (GET gets 405), so a script that polls with GET fails here.

Run with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import base64
import http.server
import json
import os
import shutil
import subprocess
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
PUBLISH = os.path.join(SCRIPTS_DIR, "publish-maven-central.sh")


class _StubHandler(http.server.BaseHTTPRequestHandler):
    """Serves /upload and /status; everything else is rejected.

    ``states`` is the list of deploymentState values /status answers with, one
    per poll; the last value repeats once the list runs out. ``uploads``
    records one entry per upload request.
    """

    states = ["PUBLISHED"]
    uploads = []
    status_calls = 0

    def _reply(self, code, body=b""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    # The real status endpoint requires POST, so every other method is
    # rejected: a script that polls with GET (curl's default) fails here.
    def do_GET(self):
        self._reply(405, b"method not allowed")

    do_PUT = do_GET
    do_DELETE = do_GET
    do_PATCH = do_GET

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        self.rfile.read(length)
        path = urllib.parse.urlparse(self.path).path
        if path.endswith("/upload"):
            type(self).uploads.append({
                "path": self.path,
                "authorization": self.headers.get("Authorization", ""),
                "content_type": self.headers.get("Content-Type", ""),
            })
            self._reply(200, b"stub-deployment-id")
        elif path.endswith("/status"):
            states = type(self).states
            index = min(type(self).status_calls, len(states) - 1)
            type(self).status_calls += 1
            body = json.dumps({"deploymentState": states[index]}).encode()
            self._reply(200, body)
        else:
            self._reply(404)

    def log_message(self, fmt, *args):
        pass


@unittest.skipUnless(shutil.which("jq"), "the publish script needs jq")
class PublishMavenCentralTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _StubHandler)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.thread.join(timeout=10)

    def setUp(self):
        _StubHandler.states = ["PENDING", "PUBLISHED"]
        _StubHandler.uploads = []
        _StubHandler.status_calls = 0
        bundle = tempfile.NamedTemporaryFile(suffix=".zip", delete=False)
        bundle.write(b"stub bundle")
        bundle.close()
        self.addCleanup(os.unlink, bundle.name)
        self.bundle = bundle.name

    def run_publish(self, attempts="5", interval="0"):
        env = os.environ.copy()
        env.update({
            "CENTRAL_PORTAL_TOKEN_USER": "stub-user",
            "CENTRAL_PORTAL_TOKEN_PASSWORD": "stub-password",
            "CENTRAL_PORTAL_API": "http://127.0.0.1:%d/api/v1/publisher" % self.port,
            "CENTRAL_POLL_ATTEMPTS": attempts,
            "CENTRAL_POLL_INTERVAL": interval,
        })
        return subprocess.run(
            ["bash", PUBLISH, self.bundle, "maven-v0.0.0-test"],
            capture_output=True, text=True, env=env, timeout=60)

    def test_publishes_and_polls_with_post(self):
        # The stub answers GET with 405, so reaching PUBLISHED proves the
        # script polls the status endpoint with POST.
        result = self.run_publish()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Deployment id: stub-deployment-id", result.stdout)
        self.assertIn("Published to Maven Central", result.stdout)
        self.assertEqual(len(_StubHandler.uploads), 1)
        self.assertIn("publishingType=AUTOMATIC", _StubHandler.uploads[0]["path"])
        self.assertEqual(_StubHandler.uploads[0]["authorization"],
                         "Bearer " + base64.b64encode(b"stub-user:stub-password").decode())
        # PENDING first, then PUBLISHED: the loop really polls.
        self.assertGreaterEqual(_StubHandler.status_calls, 2)

    def test_fails_when_the_deployment_fails(self):
        _StubHandler.states = ["FAILED"]
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("stub-deployment-id", result.stderr)
        self.assertIn("FAILED", result.stderr)

    def test_timeout_reports_the_deployment_id(self):
        _StubHandler.states = ["PENDING"]
        result = self.run_publish(attempts="2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("stub-deployment-id", result.stderr)
        self.assertIn("PENDING", result.stderr)

    def test_the_stub_rejects_get(self):
        # Guards the property the tests above rely on: a GET to the status
        # endpoint is not answered.
        url = "http://127.0.0.1:%d/api/v1/publisher/status?id=stub" % self.port
        try:
            urllib.request.urlopen(url, timeout=10)
        except urllib.error.HTTPError as err:
            err.close()
            self.assertEqual(err.code, 405)
        else:
            self.fail("the stub answered a GET to the status endpoint")


if __name__ == "__main__":
    unittest.main()