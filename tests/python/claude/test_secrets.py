import sys
import tempfile
import unittest
from pathlib import Path

from gateway.claude.secrets import (ProviderBindingError, bound_provider_key,
                                  read_dpapi_store, write_dpapi_store)


class ProviderBindingTests(unittest.TestCase):
    def test_binding_accepts_equivalent_endpoint_only(self):
        payload = {"providers": {"claude-test": "test-key"},
                   "provider_endpoints": {"claude-test": "https://EXAMPLE.com:443/Path/"}}
        self.assertEqual(bound_provider_key(payload, "claude-test", "https://example.com/Path"), "test-key")
        for endpoint in ("https://other.example/Path", "https://example.com:444/Path",
                         "https://example.com/path"):
            with self.subTest(endpoint=endpoint), self.assertRaises(ProviderBindingError):
                bound_provider_key(payload, "claude-test", endpoint)

    def test_legacy_and_invalid_bindings_are_not_trusted(self):
        for payload in ({"providers": {"claude-test": "test-key"}},
                        {"providers": {"claude-test": "test-key"},
                         "provider_endpoints": {"claude-test": "https://user@example.com"}},
                        {"providers": {"claude-test": " "},
                         "provider_endpoints": {"claude-test": "https://example.com"}}):
            with self.subTest(payload=payload), self.assertRaises(ProviderBindingError) as error:
                bound_provider_key(payload, "claude-test", "https://example.com")
            self.assertNotIn("test-key", str(error.exception))


@unittest.skipUnless(sys.platform == "win32", "DPAPI is Windows-only")
class DpapiSecretTests(unittest.TestCase):
    def test_round_trip_and_ciphertext(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "secrets.dpapi"
            payload = {
                "master_key": "local-test-key",
                "providers": {"claude-test": "provider-test-key"},
            }
            write_dpapi_store(path, payload)
            self.assertEqual(read_dpapi_store(path), payload)
            self.assertNotIn(b"provider-test-key", path.read_bytes())


if __name__ == "__main__":
    unittest.main()

