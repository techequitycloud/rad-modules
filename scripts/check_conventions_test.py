#!/usr/bin/env python3
"""Focused tests for scripts/check_conventions.py check 10 (no ${var.*} in local-exec).

Run: python3 scripts/check_conventions_test.py
"""
import sys
sys.dont_write_bytecode = True  # keep scripts/ free of __pycache__
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_conventions as cc  # noqa: E402

VARIABLES = '''variable "gke_cluster" {
  description = "Cluster name. {{UIMeta group=3 order=301 }}"
  type        = string
}
'''

BAD = '''resource "null_resource" "install" {
  provisioner "local-exec" {
    command = <<-EOF
      gcloud container clusters get-credentials ${var.gke_cluster}
    EOF
  }
}
'''

BAD_QUOTED = '''resource "null_resource" "x" {
  provisioner "local-exec" {
    command = "echo ${var.gke_cluster}"
  }
}
'''

GOOD = '''resource "null_resource" "install" {
  triggers = { cluster_name = var.gke_cluster }
  provisioner "local-exec" {
    command = <<-EOF
      gcloud container clusters get-credentials "$GKE_CLUSTER" $${EXTRA:+"--flag=$EXTRA"}
      echo "$${var.not_interpolated}"
    EOF
    environment = {
      GKE_CLUSTER = var.gke_cluster
    }
  }
  provisioner "local-exec" {
    when    = destroy
    command = "echo \\"$GKE_CLUSTER\\""
    environment = {
      GKE_CLUSTER = self.triggers.cluster_name
    }
  }
}
'''


def findings_for(feature_tf: str):
    with tempfile.TemporaryDirectory() as tmp:
        mod = Path(tmp) / "Test_Module"
        mod.mkdir()
        (mod / "variables.tf").write_text(VARIABLES)
        (mod / "feature.tf").write_text(feature_tf)
        return [m for sev, m in cc.check_module(mod) if sev == "FAIL" and "local-exec" in m]


class LocalExecInterpolation(unittest.TestCase):
    def test_heredoc_interpolation_fails(self):
        fails = findings_for(BAD)
        self.assertEqual(len(fails), 1)
        self.assertIn("var.gke_cluster", fails[0])

    def test_quoted_command_interpolation_fails(self):
        self.assertEqual(len(findings_for(BAD_QUOTED)), 1)

    def test_environment_pattern_passes(self):
        self.assertEqual(findings_for(GOOD), [])

    def test_repo_modules_pass(self):
        modules = Path(__file__).resolve().parent.parent / "modules"
        for mod in sorted(p for p in modules.iterdir() if cc.is_module_dir(p)):
            fails = [m for sev, m in cc.check_module(mod) if sev == "FAIL" and "local-exec" in m]
            self.assertEqual(fails, [], mod.name)


if __name__ == "__main__":
    unittest.main()
