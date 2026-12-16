#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/builder/collect-build.sh - runs ON THE BUILD HOST (sent by lp/10-deploy.sh with VAR=<build variant> prepended).
# Prints the raw image path and the PCR4/7/12 reference values of the finished KIWI build as LP_RAW= / LP_PCRn= lines.
R=$(ls /root/p2/eks-"$VAR"/*.raw 2>/dev/null | head -1)
echo "LP_RAW=$R"
J=/root/p2/eks-"$VAR"/pcr_measurements.json
for n in 4 7 12; do
  echo "LP_PCR$n=$(sed -n "s/.*\"PCR$n\": *\"\([0-9a-fA-F]*\)\".*/\1/p" "$J" 2>/dev/null | head -1)"
done
