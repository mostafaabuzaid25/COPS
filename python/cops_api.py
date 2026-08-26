#!/usr/bin/env python3
"""COPS — Cluster Operations Platform & Services API.

Serves data that was collected into COPS_DATA_DIR so the Shiny frontend can
read it via COPS_API_BASE or fallback to direct filesystem reads.
"""

import json
import os
from pathlib import Path

from fastapi import FastAPI, HTTPException
from fastapi.responses import JSONResponse

COPS_DIR = Path(os.environ.get("COPS_DATA_DIR", os.environ.get("COPS_DIR", "/etc/cops-hpc")))

app = FastAPI(title="COPS HPC API")


def _load_json(path: Path):
    if not path.exists():
        raise HTTPException(status_code=404, detail=f"Not found: {path}")
    with open(path) as f:
        return json.load(f)


@app.get("/")
def root():
    return {"status": "ok", "cops_dir": str(COPS_DIR)}


@app.get("/clusters")
def get_clusters():
    return _load_json(COPS_DIR / "clusters" / "clusters.json")


@app.get("/nodes")
def list_nodes():
    files = sorted((COPS_DIR / "nodes").glob("*.json"))
    return {"nodes": [f.stem for f in files]}


@app.get("/nodes/{node}")
def get_node(node: str):
    return _load_json(COPS_DIR / "nodes" / f"{node}.json")


@app.get("/slurm/{cluster}")
def get_slurm(cluster: str):
    return _load_json(COPS_DIR / "slurm" / f"{cluster}.json")


if __name__ == "__main__":
    import uvicorn

    port = int(os.environ.get("COPS_API_PORT", "8000"))
    uvicorn.run(app, host="127.0.0.1", port=port)
