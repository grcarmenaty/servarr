#!/usr/bin/env bash
# What the maintenance agent decides by itself, and every guardrail on its own.
source /repo/tests/lib.sh
check "the second level" python3 /root/servarr/aiops/test_senior.py
check "decisions and guardrails" python3 /root/servarr/aiops/test_decide.py
check "the security guard and its feed" python3 /root/servarr/aiops/test_guard.py
finish
