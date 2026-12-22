"""Exercise the published pilot commands in a clean working directory."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from statistics import mean

ROOT = Path(__file__).resolve().parents[1]


class PilotRegression(unittest.TestCase):
    def test_pilot(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            for folder in ("scripts", "julia"):
                shutil.copytree(ROOT / folder, work / folder)
            (work / "papers").symlink_to(ROOT / "papers")
            data = work / "data"
            (data / "raw").mkdir(parents=True)
            archive = ROOT / "data/raw/C3E1_20230214.zip"
            if archive.exists():
                (data / "raw" / archive.name).symlink_to(archive)

            def run(*cmd):
                print("+", *cmd, flush=True)
                subprocess.run(cmd, cwd=work, check=True, env=dict(os.environ, MPLBACKEND="Agg"))

            run(sys.executable, "scripts/fetch_goc3.py")
            julia = ("julia", "--project=julia")
            run(*julia, "-e", "using Pkg; Pkg.instantiate()")
            run(*julia, "julia/scripts/audit.jl")
            run(*julia, "julia/scripts/placement.jl")
            run(*julia, "julia/scripts/pilot.jl")
            run(*julia, "julia/scripts/experiment_a.jl")
            run("uv", "run", "--no-project", "--with", "matplotlib>=3.8",
                "--with", "pymupdf", "python", "scripts/plot_pilot.py")
            self.check_outputs(data)
            self.check_experiment_a(data)

    def check_outputs(self, data):
        scores = json.loads((data / "placement.json").read_text())
        self.assertEqual(len(scores), 91)
        self.assertEqual(len({frozenset(s["pair"]) for s in scores}), 91)
        # Two placements can tie to solver precision.
        pair = {"xfr_02", "xfr_12"}
        valid = [s for s in scores if not s["failures"]]
        chosen = next(s for s in valid if set(s["pair"]) == pair)
        self.assertAlmostEqual(chosen["score"], min(s["score"] for s in valid), delta=1e-6)

        for offset, penalty, target, expected in [
            (20000, 100, 500, (0.481, 0.458, 0.166)),
            (30000, 10, 100, (0.501, 0.484, 0.148)),
            (30000, 100, 100, (0.467, 0.452, 0.151)),
            (30000, 1000, 100, (0.389, 0.382, 0.099)),
        ]:
            with self.subTest(offset=offset, penalty=penalty):
                path = data / f"pilot-{offset}-{penalty}.jsonl"
                rows = [json.loads(line) for line in path.read_text().splitlines()]
                self.assertEqual([r["seed"] for r in rows], list(range(offset+1, offset+1+len(rows))))
                accepted = [r for r in rows if "rejected" not in r]
                self.assertEqual(len(accepted), target)
                for r in accepted:
                    self.assertEqual(set(r["shifts"]), pair)
                    self.assertEqual(r["penalty"], penalty)
                    self.assertGreater(r["initial"]["count"], 0)
                    self.assertLessEqual(r["initial"]["peak"], 150.001)
                shared = [r for r in accepted if r["fixed"] and r["rounded"]]
                self.assertGreaterEqual(len(shared), 0.95 * target)
                for method, total in zip(("initial", "fixed", "rounded"), expected):
                    stats = [r[method] for r in shared]
                    self.assertAlmostEqual(mean(m["total"] for m in stats), total, delta=0.01)
                    for m in stats:
                        self.assertEqual(len(m["excess"]), 43)
                        self.assertAlmostEqual(sum(m["excess"]), m["total"], delta=1e-6)
                        self.assertLessEqual(m["vmax"], 1e-6)
        self.assertTrue((data / "pilot-ecdf.png").read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))

    def check_experiment_a(self, data):
        report = json.loads((data / "experiment-a-accounting.json").read_text())
        self.assertEqual(report["config"]["target"], 500)
        obj_max_eval_max = report["obj_max"]["eval_max"]
        obj_max_eval_sum = report["obj_max"]["eval_sum"]
        obj_sum_eval_sum = report["obj_sum"]["eval_sum"]
        self.assertEqual(obj_max_eval_max["accepted"], 500)
        self.assertEqual(obj_sum_eval_sum["accepted"], 500)
        self.assertGreaterEqual(obj_max_eval_max["shared"], 475)
        self.assertGreaterEqual(obj_sum_eval_sum["shared"], 475)
        self.assertGreaterEqual(report["matched"]["count"], 450)
        # Re-evaluating the same states under :sum must lie in [1x, 2x] of :max with identical LL_max.
        for stage in ("initial", "fixed", "rounded"):
            m_max = obj_max_eval_max[stage]
            m_sum = obj_max_eval_sum[stage]
            self.assertGreaterEqual(m_sum["ol_ttl"], m_max["ol_ttl"] - 1e-6)
            self.assertLessEqual(m_sum["ol_ttl"], 2 * m_max["ol_ttl"] + 1e-6)
            self.assertAlmostEqual(m_sum["ll_max"], m_max["ll_max"], delta=1e-6)
            self.assertAlmostEqual(m_sum["n_ol_lines"], m_max["n_ol_lines"], delta=1e-6)
            self.assertGreaterEqual(m_sum["n_ol_terminals"], m_max["n_ol_lines"] - 1e-6)
        # Frozen reference matches pilot regression targets.
        self.assertAlmostEqual(obj_max_eval_max["initial"]["ol_ttl"], 0.481, delta=0.01)
        self.assertAlmostEqual(obj_max_eval_max["rounded"]["ol_ttl"], 0.166, delta=0.01)
        # Directional objective increases effective penalty on two-ended overloads, lowering peak loading.
        self.assertLess(obj_sum_eval_sum["initial"]["ll_max"], obj_max_eval_max["initial"]["ll_max"])


if __name__ == "__main__":
    unittest.main()
