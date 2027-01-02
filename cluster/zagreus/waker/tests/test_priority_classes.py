"""No class a runner names may evict a running job (../../README.md, "Priority").

A pod that evicts a running job costs that job: GitHub reports a lost runner
about ten minutes later and fails it. So every PriorityClass a runner manifest
names must be preemptionPolicy Never. Manifests are read as text, as the other
manifest checks are (CI has no YAML library).
"""

import os
import re
import unittest

ZAGREUS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
BUILDER = os.path.join("runners", "spritz", "docker-amd64.yaml")


def documents():
    """(path under cluster/zagreus, document), for core/ and runners/."""
    for sub in ("core", "runners"):
        for dirpath, _, files in os.walk(os.path.join(ZAGREUS, sub)):
            for f in sorted(files):
                if f.endswith(".yaml"):
                    path = os.path.join(dirpath, f)
                    with open(path) as fh:
                        for doc in re.split(r"^---\n", fh.read(), flags=re.M):
                            yield os.path.relpath(path, ZAGREUS), doc


def field(doc, pattern):
    m = re.search(pattern, doc, re.M)
    return m.group(1).strip('"') if m else None


def sync_wave(doc):
    return int(field(doc, r"^    argocd\.argoproj\.io/sync-wave: (\S+)$") or 0)


def builder():
    """(class of its runner pods, its Application's sync wave). Read from the
    part after "template:" at the values' indent: the listener has its own."""
    doc, = [d for path, d in documents() if path == BUILDER and re.search(r"^kind: Application$", d, re.M)]
    _, runner = doc.split("\n        template:\n", 1)
    return field(runner, r"^            priorityClassName: (\S+)$"), sync_wave(doc)


def priority_classes():
    return {field(doc, r"^  name: (\S+)$"): {
                "file": path,
                "value": int(field(doc, r"^value: (-?\d+)$")),
                # Kubernetes' default when the field is left out.
                "policy": field(doc, r"^preemptionPolicy: (\S+)$") or "PreemptLowerPriority",
                "wave": sync_wave(doc)}
            for path, doc in documents() if re.search(r"^kind: PriorityClass$", doc, re.M)}


class PriorityClasses(unittest.TestCase):
    def test_no_class_a_runner_uses_may_preempt(self):
        classes = priority_classes()
        used = {}
        for path, doc in documents():
            if path.startswith("runners"):
                for name in re.findall(r"^\s+priorityClassName: (\S+)$", doc, re.M):
                    used.setdefault(name, path)
        # light, queued, dev and the release builder's.
        self.assertGreaterEqual(len(used), 4, used)
        for name, path in used.items():
            self.assertIn(name, classes, f"{path}: unknown PriorityClass")
            self.assertEqual(classes[name]["policy"], "Never", f"{path} runs at {name}, which evicts running jobs")

    def test_the_release_builder_is_tried_before_general_ci(self):
        name, _ = builder()
        classes = priority_classes()
        self.assertGreater(classes[name]["value"], 0)
        self.assertEqual(classes[name]["value"], max(c["value"] for c in classes.values()))

    def test_the_release_builders_class_exists_before_its_pods(self):
        # Same file, so the same Argo Application, and an earlier wave: ARC
        # marks a runner failed for good if its pod names a missing class.
        name, wave = builder()
        cls = priority_classes()[name]
        self.assertEqual(cls["file"], BUILDER)
        self.assertLess(cls["wave"], wave)


if __name__ == "__main__":
    unittest.main()
