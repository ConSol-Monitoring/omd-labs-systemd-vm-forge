import importlib.util
import os
import tempfile
import unittest
from unittest.mock import patch

os.environ.setdefault('TOKEN', 'test')
os.environ.setdefault('RELEASE', '2026.12.10')
spec = importlib.util.spec_from_file_location('base_guard', '.github/scripts/base-release-guard.py')
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


class BaseGuardTest(unittest.TestCase):
    def run_guard(self, artifacts, current):
        def get(path):
            if path.endswith('/manifests/latest'):
                return None
            return {} if path.rsplit('/', 1)[-1] in artifacts else None
        with tempfile.NamedTemporaryFile() as output, patch.dict(os.environ, GITHUB_OUTPUT=output.name), patch.object(guard, 'get', side_effect=get), patch.object(guard, 'latest_version', return_value=current):
            guard.main()
            output.seek(0)
            return output.read().decode()

    def test_numeric_order_and_older_release(self):
        self.assertIn('promote_rocky=true', self.run_guard(set(), (2026, 12, 2)))
        self.assertIn('promote_rocky=false', self.run_guard(set(), (2027, 1, 1)))

    def test_existing_and_partial(self):
        artifacts = {'2026.12.10', '2026.12.10-amd64', '2026.12.10-arm64'}
        self.assertIn('publish=false', self.run_guard(artifacts, None))
        with self.assertRaisesRegex(ValueError, 'partial'):
            self.run_guard({'2026.12.10-amd64'}, None)

    def test_missing_latest_metadata_fails(self):
        with patch.object(guard, 'get', return_value={'manifests': []}):
            with self.assertRaisesRegex(ValueError, 'no linux/amd64'):
                guard.latest_version('image')

    def test_invalid_version(self):
        for value in ('2026.13.1', '2026.00.1', '2026.12.0', ''):
            with self.assertRaises(ValueError):
                guard.version(value)


if __name__ == '__main__':
    unittest.main()

class WorkflowContractTest(unittest.TestCase):
    def test_base_trigger_and_build_failure_gate(self):
        from pathlib import Path
        workflow = Path('.github/workflows/base-release.yml').read_text(encoding='utf-8')
        self.assertIn("tags: ['base-*']", workflow)
        self.assertNotIn('branches:', workflow)
        self.assertIn('needs: [resolve, build]', workflow)
        self.assertIn('ref: ${{ needs.resolve.outputs.commit }}', workflow)
        self.assertIn('os: [rocky, debian]', workflow)
        self.assertIn('arch: amd64', workflow)
        self.assertIn('arch: arm64', workflow)
        self.assertIn('pull: true', workflow)
        self.assertIn('org.opencontainers.image.revision=${{ needs.resolve.outputs.commit }}', workflow)
        self.assertIn('org.opencontainers.image.version=${{ needs.resolve.outputs.release }}', workflow)
