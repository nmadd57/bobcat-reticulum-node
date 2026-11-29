#!/bin/sh
# Regenerate the hashed lock files the installer installs from (sx1302_rns/requirements/*.txt).
# Needs docker. Resolves on Python 3.11 (the oldest the images ship) and records the hash of every published file, so the
# same lock works on any CPU. Review the diff, run the installer tests, commit.
set -eu
cd "$(dirname "$0")/../sx1302_rns/requirements"
tar c base.in webui.in | docker run -i --rm python:3.11-slim sh -c '
  mkdir /r && cd /r && tar x
  pip install -q pip-tools >/dev/null 2>&1
  pip-compile -q --generate-hashes --allow-unsafe --strip-extras --no-header --output-file base.txt base.in
  pip-compile -q --generate-hashes --allow-unsafe --strip-extras --no-header --output-file webui.txt webui.in
  tar c base.txt webui.txt' | tar x
