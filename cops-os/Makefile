PYTHON ?= python3
RSCRIPT ?= Rscript
WORKSPACE ?= /tmp
BASE_ISO ?=
BASE_SHA256 ?=
VNC_PORT ?= 5913
FIRMWARE_CODE ?=
FIRMWARE_VARS_TEMPLATE ?=
BASE_TEMPLATE ?=
BASE_SHA512 ?=
DNS_SERVER ?=
IMAGES_DIR ?=

.PHONY: test test-python test-domain preflight audit-upstream test-kvm-boot build-lxc-images verify-lxc-images

test: test-python test-domain

test-python:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -m unittest discover -s tests -p 'test_*.py' -v

test-domain:
	cd .. && $(RSCRIPT) --vanilla cops-os/tests/test-data-schema.R
	cd .. && $(RSCRIPT) --vanilla cops-os/tests/test-data-domain.R
	cd .. && $(RSCRIPT) --vanilla tests/test-data-service-client.R

preflight:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) scripts/preflight.py --workspace "$(WORKSPACE)" $(if $(BASE_ISO),--base-iso "$(BASE_ISO)") $(if $(BASE_SHA256),--base-sha256 "$(BASE_SHA256)")

audit-upstream:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) upstream/audit.py --verify upstream/source-manifest.json

# Explicitly a boot/console target. It does not claim an unattended install.
# WORKSPACE must be an existing empty private directory; no host disk is passed.
test-kvm-boot:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) scripts/kvm_console.py --iso "$(BASE_ISO)" --sha256 "$(BASE_SHA256)" --workspace "$(WORKSPACE)" --vnc-port "$(VNC_PORT)" $(if $(FIRMWARE_CODE),--firmware-code "$(FIRMWARE_CODE)") $(if $(FIRMWARE_VARS_TEMPLATE),--firmware-vars-template "$(FIRMWARE_VARS_TEMPLATE)")

# Builds the two inventory-domain POC rootfs images, not full release services.
build-lxc-images:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) containers/build_inventory_poc.py --base-template "$(BASE_TEMPLATE)" --base-sha512 "$(BASE_SHA512)" --workspace "$(WORKSPACE)" --dns-server "$(DNS_SERVER)"

# Artifact runtime proof in private namespaces/chroots; LXC dispatch is separate.
verify-lxc-images:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) containers/verify_inventory_poc.py --images-dir "$(IMAGES_DIR)" --workspace "$(WORKSPACE)"
