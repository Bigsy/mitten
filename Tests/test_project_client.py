import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


CLIENT = Path(__file__).resolve().parents[1] / "Fixtures/orbstack-clojure/project_client.py"


class ProjectClientTests(unittest.TestCase):
    def test_request_body_options_require_a_file(self):
        for flag, value in (("--method", "PATCH"), ("--content-type", "application/edn")):
            with self.subTest(flag=flag):
                result = subprocess.run([
                    sys.executable, "-B", CLIENT, "unused.json", "http://127.0.0.1:31015", "missing-body",
                    "--java", "unused-java", "--classpath", "unused-jars", flag, value,
                ], capture_output=True, text=True, timeout=5)

                self.assertEqual(result.returncode, 2)
                self.assertIn(f"{flag} requires --body-file", result.stderr)

    def test_typed_file_reaches_the_jvm_with_the_default_post_method(self):
        with TemporaryDirectory() as scratch:
            directory = Path(scratch)
            config = directory / "client.json"
            config.touch(mode=0o600)
            config.write_text(json.dumps({"version": 1, "proxyHost": "127.0.0.1", "proxyPort": 31014, "username": "mitten",
                                          "password": "0" * 64, "origins": ["http://127.0.0.1:31015"]}))
            java = directory / "java"
            java.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
            java.chmod(0o700)
            for content_type, payload in (("application/edn", '{:value #mitten/item "café"}\n'.encode()),
                                          ("application/x-www-form-urlencoded", b"value=caf%C3%A9&value="),
                                          ("application/octet-stream", bytes.fromhex("00 ff c3 28 0d 0a 80 fe 41 00 f5 5a 7f 01 42 00"))):
                with self.subTest(content_type=content_type):
                    body = directory / "request.body"
                    body.write_bytes(payload)
                    result = subprocess.run([
                        sys.executable, "-B", CLIENT, config, "http://127.0.0.1:31015", "typed-body",
                        "--java", java, "--classpath", str(directory / "jars/*"), "--body-file", body,
                        "--content-type", content_type,
                    ], capture_output=True, text=True, timeout=5)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.splitlines()[-3:], [str(body), "POST", content_type])

    def test_missing_configuration_explains_how_to_reveal_the_current_one(self):
        with TemporaryDirectory() as scratch:
            directory = Path(scratch)
            java = directory / "java"
            launched = directory / "java-launched"
            java.write_text('#!/bin/sh\ntouch "$(dirname "$0")/java-launched"\n')
            java.chmod(0o700)

            result = subprocess.run([
                sys.executable, "-B", CLIENT, directory / "client.json", "http://127.0.0.1:31015", "missing-config",
                "--java", java, "--classpath", str(directory / "jars/*"),
            ], capture_output=True, text=True, timeout=5)

            self.assertEqual(result.returncode, 2)
            self.assertIn("Reveal Client Configuration", result.stderr)
            self.assertIn("replace the service's JSON copy and its public capture CA for HTTPS", result.stderr)
            self.assertNotIn("Traceback", result.stderr)
            self.assertFalse(launched.exists())

    def test_capture_ca_arguments_follow_the_scheme_and_client_environment(self):
        with TemporaryDirectory() as scratch:
            directory = Path(scratch)
            config = directory / "client.json"
            config.touch(mode=0o600)
            java = directory / "java"
            java.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
            java.chmod(0o700)
            mac_ca = str(directory / "mac-only.pem")
            worker_ca = "/session/capture-ca.pem"

            cases = [
                ("host.docker.internal", "orders", "http", [], ""),
                ("host.docker.internal", "orders", "https", ["--public-capture-ca", worker_ca], worker_ca),
                ("host.docker.internal", "orders", "https", [], None),
                ("127.0.0.1", "127.0.0.1", "https", [], mac_ca),
            ]
            for proxy, origin, scheme, options, ca in cases:
                with self.subTest(proxy=proxy, scheme=scheme, options=options):
                    config.write_text(json.dumps({"version": 1, "proxyHost": proxy, "proxyPort": 31014, "username": "mitten",
                                                  "password": "0" * 64, "captureCA": mac_ca,
                                                  "origins": [f"http://{origin}:8080", f"https://{origin}:8443"]}))
                    port = 8080 if scheme == "http" else 8443
                    result = subprocess.run([
                        sys.executable, "-B", CLIENT, config, f"{scheme}://{origin}:{port}", "guide-marker",
                        "--java", java, "--classpath", str(directory / "jars/*"), *options,
                    ], capture_output=True, text=True, timeout=5)

                    if ca is None:
                        self.assertEqual(result.returncode, 2)
                        self.assertIn("Provide --public-capture-ca", result.stderr)
                        self.assertEqual(result.stdout, "")
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(result.stdout.splitlines()[-8:-5], [scheme, "guide-marker", ca])
