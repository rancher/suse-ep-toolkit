import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = (
    Path(__file__).resolve().parents[2]
    / "modules/distribution/suse-observability/read-rancher-oidc.sh"
)
CLIENT_ID = "demo-client"
SECRET = 'dummy-"secret\\with\na newline'

# Advance the shell clock instead of waiting two minutes in the timeout tests.
MOCKS = r"""
sleep() { SECONDS=$((SECONDS + $1)); }

kubectl() {
  if [[ "$1" != --kubeconfig || "$2" != "$TEST_KUBECONFIG" ||
        "$3" == --request-timeout=0s || "$5" != --ignore-not-found ]]; then
    echo "Unexpected kubectl arguments" >&2
    return 2
  fi

  case "$6" in
    oidcclients.management.cattle.io/oidc-observability)
      field=client
      value=$TEST_CLIENT_ID
      ;;
    "secret/$TEST_CLIENT_ID")
      field=secret
      value=$TEST_SECRET_BASE64
      ;;
    *) return 2 ;;
  esac

  printf '%s\n' "$field" >> "$TEST_TRACE"
  case "$TEST_CASE:$field" in
    denied:client) echo "Forbidden" >&2; return 1 ;;
    no_client:client|no_secret:secret) return 0 ;;
    delayed:*)
      if [[ $(grep -c "^$field$" "$TEST_TRACE") == 1 ]]; then
        return 0
      fi
      ;;
  esac
  printf '%s' "$value"
}
"""


class OidcCredentialsTest(unittest.TestCase):
    def run_lookup(self, scenario):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            mocks = path / "mocks.sh"
            mocks.write_text(MOCKS)
            trace = path / "requests"
            kubeconfig = str(path / "kube config.yaml")
            result = subprocess.run(
                ["bash", str(SCRIPT), kubeconfig],
                env=dict(
                    os.environ,
                    BASH_ENV=str(mocks),
                    TEST_CASE=scenario,
                    TEST_TRACE=str(trace),
                    TEST_KUBECONFIG=kubeconfig,
                    TEST_CLIENT_ID=CLIENT_ID,
                    TEST_SECRET_BASE64=base64.b64encode(SECRET.encode()).decode(),
                ),
                capture_output=True,
                text=True,
                timeout=5,
            )
            return result, trace.read_text().splitlines()

    def test_ready_and_delayed_credentials(self):
        for scenario, expected_calls in (
            ("ready", ["client", "secret"]),
            ("delayed", ["client", "client", "secret", "secret"]),
        ):
            with self.subTest(scenario=scenario):
                result, calls = self.run_lookup(scenario)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stderr, "")
                fields = json.loads(result.stdout)
                self.assertEqual(base64.b64decode(fields["client_id_base64"]).decode(), CLIENT_ID)
                self.assertEqual(base64.b64decode(fields["client_secret_base64"]).decode(), SECRET)
                self.assertEqual(calls, expected_calls)

    def test_missing_fields_and_access_errors(self):
        for scenario, diagnostic, retried_field in (
            ("no_client", "Timed out waiting for status.clientID", "client"),
            ("no_secret", "Timed out waiting for client-secret-1", "secret"),
            ("denied", "Could not read status.clientID", "client"),
        ):
            with self.subTest(scenario=scenario):
                result, calls = self.run_lookup(scenario)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertIn(diagnostic, result.stderr)
                self.assertNotIn(SECRET, result.stderr)
                self.assertNotIn(base64.b64encode(SECRET.encode()).decode(), result.stderr)
                if scenario == "no_secret":
                    self.assertEqual(calls[0], "client")
                    calls = calls[1:]
                if scenario == "denied":
                    self.assertEqual(calls, ["client"])
                else:
                    self.assertGreater(len(calls), 1)
                    self.assertEqual(set(calls), {retried_field})


if __name__ == "__main__":
    unittest.main()
