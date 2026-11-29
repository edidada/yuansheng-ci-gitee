"""Compatibility aliases for archived MXNet on modern NumPy."""
from __future__ import annotations

import warnings

try:
    import numpy as _np
except ImportError:
    _np = None

if _np is not None:
    _ALIASES = {
        "bool": bool,
        "int": int,
        "float": float,
        "complex": complex,
        "object": object,
        "str": str,
    }
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", FutureWarning)
        for name, value in _ALIASES.items():
            if name not in _np.__dict__:
                setattr(_np, name, value)
