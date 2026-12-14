from pathlib import Path
import unittest

import yaml


WORKFLOW = Path(__file__).resolve().parents[2] / ".github/workflows/windows-beta.yml"


class WindowsBetaWorkflowSafetyTests(unittest.TestCase):
    def test_manual_build_uploads_artifact_without_publishing_release_by_default(self):
        workflow = yaml.load(WORKFLOW.read_text(), Loader=yaml.BaseLoader)
        inputs = workflow["on"]["workflow_dispatch"]["inputs"]
        steps = workflow["jobs"]["build"]["steps"]
        upload = next(step for step in steps if step.get("name") == "Upload installer and update feed")
        release = next(step for step in steps if step.get("name") == "Publish GitHub release and update feed")

        self.assertEqual(inputs["publish_release"]["default"], "false")
        self.assertEqual(inputs["upload_artifact"]["default"], "true")
        self.assertEqual(upload["if"], "inputs.upload_artifact")
        self.assertEqual(release["if"], "inputs.publish_release")

    def test_artifact_upload_requires_azure_signing_configuration(self):
        workflow = yaml.load(WORKFLOW.read_text(), Loader=yaml.BaseLoader)
        steps = workflow["jobs"]["build"]["steps"]
        guard = next(step for step in steps if step.get("name") == "Require Azure signing for artifact upload")
        detect_index = next(i for i, step in enumerate(steps) if step.get("id") == "artifact_signing")
        guard_index = steps.index(guard)
        upload_index = next(i for i, step in enumerate(steps) if step.get("name") == "Upload installer and update feed")

        self.assertLess(detect_index, guard_index)
        self.assertLess(guard_index, upload_index)
        self.assertEqual(
            guard["if"],
            "inputs.upload_artifact && steps.artifact_signing.outputs.available != 'true'",
        )
        self.assertIn("exit 1", guard["run"])

    def test_azure_signing_covers_all_unsigned_binaries_and_cleans_catalog_before_pack(self):
        workflow = yaml.load(WORKFLOW.read_text(), Loader=yaml.BaseLoader)
        steps = workflow["jobs"]["build"]["steps"]
        collect = next(step for step in steps if step.get("name") == "Collect unsigned binaries for Azure Artifact Signing")
        sign = next(step for step in steps if step.get("name") == "Sign Amanu payload with Azure Artifact Signing")
        cleanup = next(step for step in steps if step.get("name") == "Remove temporary signing catalog")
        pack = next(step for step in steps if step.get("name") == "Package with Azure Artifact Signing")

        self.assertLess(steps.index(collect), steps.index(sign))
        self.assertLess(steps.index(sign), steps.index(cleanup))
        self.assertLess(steps.index(cleanup), steps.index(pack))
        self.assertIn("'.exe', '.dll'", collect["run"])
        self.assertIn("Status -ne 'Valid'", collect["run"])
        self.assertIn("files-catalog", sign["with"])
        self.assertIn("amanu-sign-catalog.txt", sign["with"]["files-catalog"])
        self.assertIn("amanu-sign-catalog.txt", cleanup["run"])


if __name__ == "__main__":
    unittest.main()
