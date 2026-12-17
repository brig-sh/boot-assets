# Copyright (c) 2026, NOFire AI
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

#? ARCH Guest architecture to build for: arm64 or x86_64 (default: host)
ARCH    ?= $(shell uname -m | sed -e 's/aarch64/arm64/' -e 's/amd64/x86_64/')
#? PROFILE Kernel profile: minimal (headless), desktop (adds the GUI stack) or nested (adds KVM and vhost)
PROFILE ?= minimal
#? FLAVOR Bundle flavor for push and pull: empty (the default bundle) or nested
FLAVOR ?=
#? EXTRA_CONFIG Kernel config fragments applied after PROFILE, colon-separated
EXTRA_CONFIG ?=
#? EXTRA_SRC Driver directories built into the kernel as drivers/<name>, colon-separated
EXTRA_SRC ?=
#? VERSION Bundle version; also the immutable registry tag prefix
VERSION := $(shell cat $(CURDIR)/VERSION)
#? KERNEL_SOURCE The kernel's source artifact, <registry>/<repo>@sha256:<digest>; required by push
KERNEL_SOURCE ?=
#? DIST Output directory (default: ${CWD}/dist/${ARCH})
#? EMBED A static program to build into urunit, started before the root mount
EMBED ?=
DIST    ?= $(CURDIR)/dist/$(ARCH)

KERNEL_FILE := $(if $(filter arm64,$(ARCH)),Image,bzImage)

.DEFAULT_GOAL := help

## bundle Build every asset for ARCH into DIST.
.PHONY: bundle
bundle: kernel initrd
	@echo "== $(DIST) =="
	@ls -l $(DIST)

## kernel Build the guest kernel for ARCH (slow; ccache is reused).
.PHONY: kernel
kernel:
	ARCH=$(ARCH) PROFILE=$(PROFILE) OUT=$(DIST) \
		EXTRA_CONFIG="$(EXTRA_CONFIG)" EXTRA_SRC="$(EXTRA_SRC)" \
		$(CURDIR)/kernel/build-kernel.sh

## kernel-example Build the example variant (Rust, one built-in driver) into DIST.
.PHONY: kernel-example
kernel-example:
	$(MAKE) kernel \
		EXTRA_CONFIG=$(CURDIR)/kernel/example/example.config \
		EXTRA_SRC=$(CURDIR)/kernel/example/example_hello

## initrd Build the generic container-boot initrd for ARCH: urunit and its links.
.PHONY: initrd
initrd: urunit
	URUNIT=$(DIST)/urunit \
		$(CURDIR)/initrd/build-container-initrd.sh $(ARCH) \
		$(DIST)/container-initrd $(DIST)/payload

## urunit Build urunit, the static C binary the initrd is made of, for ARCH.
.PHONY: urunit
urunit:
	EMBED="$(EMBED)" $(CURDIR)/urunit/build-urunit.sh $(ARCH) $(DIST)/urunit

## push Push DIST to the registry as PLATFORM (e.g. make push PLATFORM=darwin-arm64 KERNEL_SOURCE=...).
.PHONY: push
push:
	@test -n "$(PLATFORM)" || { echo "set PLATFORM=<os>-<arch>, e.g. darwin-arm64" >&2; exit 1; }
	KERNEL_SOURCE="$(KERNEL_SOURCE)" FLAVOR="$(FLAVOR)" $(CURDIR)/oci/push-bundle.sh $(PLATFORM) $(DIST) $(VERSION)

## pull Fetch this host's bundle into the runtimes' asset directory.
.PHONY: pull
pull:
	FLAVOR="$(FLAVOR)" $(CURDIR)/oci/pull-bundle.sh $(VERSION)

## lint Shellcheck every script in the repo.
.PHONY: lint
lint:
	shellcheck -x kernel/*.sh initrd/*.sh urunit/*.sh oci/*.sh ci/*.sh

## clean Remove the build output.
.PHONY: clean
clean:
	rm -rf $(CURDIR)/dist

## help Show this help message.
.PHONY: help
help:
	@echo 'Usage: make <target> <flags>'
	@echo 'Targets:'
	@grep -w "^##" $(MAKEFILE_LIST) | sed -n 's/^## /\t/p' | sed -n 's/ /\@/p' | column -s '\@' -t
	@echo 'Flags:'
	@grep -w "^#?" $(MAKEFILE_LIST) | sed -n 's/^#? /\t/p' | sed -n 's/ /\@/p' | column -s '\@' -t
