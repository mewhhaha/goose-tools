"""Compatibility entry for the original benchmark script. Prefer goose-tools verify-gain."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from bench.verify_gain import (
    check, checked_patch, command, comparisons, consistent_gain, digest, executable, main, read_edits,
)

if __name__ == "__main__":
    sys.exit(main())
