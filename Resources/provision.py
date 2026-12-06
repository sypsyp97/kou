"""Provision pinned model snapshots. Runtime inference remains offline."""
import importlib.metadata
import json
import os
from pathlib import Path
import sys
import threading
import time

from huggingface_hub import snapshot_download
from tqdm.auto import tqdm


def _format_bytes(num_bytes: float) -> str:
    if num_bytes >= 1024 ** 3:
        return f"{num_bytes / (1024 ** 3):.2f} GB"
    return f"{num_bytes / (1024 ** 2):.0f} MB"


def _make_progress_tqdm(base_fraction: float, span_fraction: float):
    """Build a tqdm subclass that reports aggregate download progress as `PROGRESS <0..1> <detail>`."""
    lock = threading.Lock()
    state = {"totals": {}, "dones": {}, "last_emit": 0.0, "seq": 0}

    class _Reporter(tqdm):
        def __init__(self, *args, **kwargs):
            kwargs.setdefault("disable", False)
            super().__init__(*args, **kwargs)
            self._kou_key = None
            with lock:
                state["seq"] += 1
                self._kou_key = state["seq"]
                # Track byte-based file downloads only (skip tiny file-count outer bars).
                if self.unit in ("B", "iB") and self.total and self.total > 0:
                    state["totals"][self._kou_key] = float(self.total)
                    state["dones"][self._kou_key] = float(self.n or 0)

        def display(self, msg=None, pos=None):
            return

        def update(self, n=1):
            result = super().update(n)
            if self.unit in ("B", "iB") and self.total and self.total > 0:
                now = time.monotonic()
                with lock:
                    state["totals"][self._kou_key] = float(self.total)
                    state["dones"][self._kou_key] = min(float(self.n), float(self.total))
                    if now - state["last_emit"] >= 0.25:
                        state["last_emit"] = now
                        total = sum(state["totals"].values())
                        done = sum(state["dones"].values())
                        if total > 0:
                            ratio = min(1.0, max(0.0, done / total))
                            overall = base_fraction + span_fraction * ratio
                            print(
                                f"PROGRESS {overall:.4f} {_format_bytes(done)} / {_format_bytes(total)}",
                                flush=True,
                            )
            return result

        def close(self):
            if self.unit in ("B", "iB") and self.total and self.total > 0:
                with lock:
                    state["dones"][self._kou_key] = float(self.total)
            super().close()

    return _Reporter


def main():
    if importlib.metadata.version("mlx-qwen3-asr") != "0.4.4":
        raise RuntimeError("Kou requires mlx-qwen3-asr 0.4.4")
    manifest = json.loads(Path(sys.argv[1]).read_text())
    profile = sys.argv[2]
    if profile not in ("large", "small"):
        raise ValueError("Unknown model profile")
    paths = {}
    stages = [(profile, 0.0, 0.90), ("vad", 0.90, 0.10)]
    for key, base_frac, span_frac in stages:
        spec = manifest[key]
        print(f"Preparing {spec['repo']} @ {spec['revision']}", flush=True)
        print(f"PROGRESS {base_frac:.4f} {spec['repo']}", flush=True)
        options = {"repo_id": spec["repo"], "revision": spec["revision"]}
        if key == "vad":
            options["allow_patterns"] = ["silero_vad.mlmodelc/**", "config.json"]
        try:
            path = snapshot_download(**options, local_files_only=True)
        except Exception:
            path = snapshot_download(**options, tqdm_class=_make_progress_tqdm(base_frac, span_frac))
        root = Path(path)
        required = (["silero_vad.mlmodelc/model.mil", "silero_vad.mlmodelc/weights/weight.bin"]
                    if key == "vad" else
                    ["config.json", "model.safetensors", "vocab.json", "merges.txt", "tokenizer_config.json"])
        for name in required:
            if not (root / name).is_file() or (root / name).stat().st_size == 0:
                raise RuntimeError(f"Missing model file: {root / name}")
        paths[key] = str(root)
        print(f"PROGRESS {base_frac + span_frac:.4f} {spec['repo']}", flush=True)
    result = {"profile": profile, "model": manifest[profile]["repo"],
              "revision": manifest[profile]["revision"], "modelPath": paths[profile],
              "vadPath": str(Path(paths["vad"]) / "silero_vad.mlmodelc")}
    output = Path(sys.argv[3])
    output.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temporary = output.with_suffix(".tmp")
    temporary.write_text(json.dumps(result))
    temporary.chmod(0o600)
    os.replace(temporary, output)
    print("PROGRESS 1.0000 ready", flush=True)
    print("Models ready", flush=True)


if __name__ == "__main__":
    main()
