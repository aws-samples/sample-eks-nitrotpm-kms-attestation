# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
FROM public.ecr.aws/amazonlinux/amazonlinux:2023
ARG VARIANT=unset
ARG PREFIX=eksntpm
LABEL ${PREFIX}.variant=$VARIANT
# a test client only: it runs as nobody (the broker socket has mode 0666, access is decided by the broker) and has nothing to check
USER 65534:65534
HEALTHCHECK NONE
CMD ["sleep", "infinity"]
