#!/usr/bin/env bash
# What the maintenance agent decides by itself, and every guardrail on its own.
source /repo/tests/lib.sh
check "decisions and guardrails" python3 /root/servarr/aiops/test_decide.py
finish
