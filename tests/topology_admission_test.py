"""Focused registry regression tests for topology admission identities."""
from __future__ import annotations

import importlib.util
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
REGISTRY = ROOT / "config" / "service-identities.json"
ADMISSION_SCRIPT = ROOT / "scripts" / "topology-admission.py"


def _load_admission_module():
    spec = importlib.util.spec_from_file_location("topology_admission", ADMISSION_SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_qwickapps_projects_dev_resolves_to_one_canonical_identity() -> None:
    """The projects dev hostname must resolve once to its oci-main CapRover app."""
    entries = _load_admission_module().load(REGISTRY)
    matches = [
        entry
        for entry in entries
        if entry["canonical_hostname"].lower() == "qwickapps-projects-dev"
    ]

    assert len(matches) == 1, (
        "expected exactly one registry identity for qwickapps-projects-dev, "
        f"got {len(matches)}"
    )
    assert (
        matches[0]["required_host"],
        matches[0]["platform"],
        matches[0]["app"],
    ) == (
        "oci-main",
        "caprover",
        "srv-captain--qwickapps-projects-dev",
    )
