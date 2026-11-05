PYTHON ?= python3
WORKSPACE ?= /mnt/labdata

.PHONY: test preflight audit-upstream

test:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -m unittest discover -s tests -p 'test_*.py' -v

preflight:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) scripts/preflight.py --workspace "$(WORKSPACE)"

audit-upstream:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) upstream/audit.py --verify upstream/source-manifest.json
