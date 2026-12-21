"""Tests for scripts/publish-maven-central.sh and its workflow entry point.

A local stub of the Central Portal Publisher API keeps every request on the
runner: it answers POST /upload with a deployment id and POST /status with a
deploymentState, and it rejects every other method the way the real status
endpoint does (GET gets 405), so a script that polls with GET fails here.

The publish job of .github/workflows/release-android.yml is exercised too:
its own commands run from a clean workspace prepared the way the job's runner
sees it, so a workflow that calls a script the repository does not have fails
here instead of at release time.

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
REPO_ROOT = os.path.dirname(SCRIPTS_DIR)
WORKFLOW = os.path.join(REPO_ROOT, ".github", "workflows", "release-android.yml")


def _workflow_lines():
    with open(WORKFLOW, encoding="utf-8") as f:
        return f.read().splitlines()


def _job_block(lines, job_name):
    """The lines of one job, from its ``name:`` line up to the next job."""
    start = None
    for i, line in enumerate(lines):
        if line == "  %s:" % job_name:
            start = i
            break
    if start is None:
        raise AssertionError("no job %r in %s" % (job_name, WORKFLOW))
    block = []
    for line in lines[start + 1:]:
        # The next job is the first non-empty line indented less than a
        # job's content (jobs sit at two spaces, their content at four).
        if line.strip() and not line.startswith("    "):
            break
        block.append(line)
    return "\n".join(block)


def _step_run_block(lines, step_name):
    """The dedented body of the ``run:`` block of a named step.

    A line-based reader: enough for the workflow files of this repository,
    so the test can run the workflow's own commands without a YAML
    dependency.
    """
    start = None
    for i, line in enumerate(lines):
        if line.strip() == "- name: %s" % step_name:
            start = i
            break
    if start is None:
        raise AssertionError("no step %r in %s" % (step_name, WORKFLOW))
    in_run = False
    body_indent = None
    block = []
    for line in lines[start + 1:]:
        stripped = line.strip()
        if not in_run:
            if stripped.startswith("- name:"):
                break
            if stripped.startswith("run:"):
                in_run = True
            continue
        if not stripped:
            block.append("")
            continue
        indent = len(line) - len(line.lstrip())
        if body_indent is None:
            body_indent = indent
        if indent < body_indent:
            break
        block.append(line[body_indent:])
    if not in_run:
        raise AssertionError("step %r has no run block" % step_name)
    return "\n".join(block).strip("\n") + "\n"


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

    @unittest.skipUnless(shutil.which("zip"),
                         "the publish job zips the staging directory with zip")
    def test_the_publish_job_checks_out_the_repository(self):
        # The publish job starts on a fresh runner and calls
        # scripts/publish-maven-central.sh from the repository, so it must
        # check the tag out — with credentials persistence disabled, because
        # the job holds the Central Portal secrets. The checkout comes first:
        # a checkout cleans the workspace, so it must not run after the
        # download that brings the staging artifacts.
        job = _job_block(_workflow_lines(), "publish")
        self.assertIn("actions/checkout", job)
        self.assertIn("persist-credentials: false", job)
        self.assertLess(job.index("actions/checkout"),
                        job.index("download-artifact"))

    @unittest.skipUnless(shutil.which("zip"),
                         "the publish job zips the staging directory with zip")
    def test_the_publish_entry_point_runs_from_a_clean_workspace(self):
        # The publish job's own upload commands (release-android.yml), run
        # from a workspace prepared the way its runner sees one: the tagged
        # commit checked out, and the staging artifacts downloaded. The
        # scripts/ directory is taken from this repository, so a workflow
        # that calls a script the repository does not have fails here
        # instead of at release time.
        script = _step_run_block(_workflow_lines(),
                                 "Upload the deployment and wait for it")
        workspace = tempfile.mkdtemp(prefix="publish-workspace-")
        self.addCleanup(shutil.rmtree, workspace)
        stage = os.path.join(workspace, "staging-repo", "net", "projectflora",
                             "slimbridge", "0.0.0-test")
        os.makedirs(stage)
        with open(os.path.join(stage, "slimbridge-0.0.0-test.aar"), "wb") as f:
            f.write(b"stub aar")
        shutil.copytree(os.path.join(REPO_ROOT, "scripts"),
                        os.path.join(workspace, "scripts"))
        env = os.environ.copy()
        env.update({
            "CENTRAL_PORTAL_TOKEN_USER": "stub-user",
            "CENTRAL_PORTAL_TOKEN_PASSWORD": "stub-password",
            "CENTRAL_PORTAL_API": "http://127.0.0.1:%d/api/v1/publisher" % self.port,
            "CENTRAL_POLL_ATTEMPTS": "5",
            "CENTRAL_POLL_INTERVAL": "0",
            "TAG": "maven-v0.0.0-test",
        })
        result = subprocess.run(["bash", "-c", script], cwd=workspace,
                                capture_output=True, text=True, env=env,
                                timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Deployment id: stub-deployment-id", result.stdout)
        self.assertIn("Published to Maven Central", result.stdout)
        self.assertEqual(len(_StubHandler.uploads), 1)


if __name__ == "__main__":
    unittest.main()
