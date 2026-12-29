#!/usr/bin/env bash
# What the decision model hands over, and what the stronger one may and may not do.
source /repo/tests/lib.sh
check "the second level" python3 /root/servarr/aiops/test_senior.py
finish
