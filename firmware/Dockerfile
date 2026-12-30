FROM public.ecr.aws/docker/library/debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends make python3 file libusb-1.0-0 libusb-0.1-4 liblz4-1 && rm -rf /var/lib/apt/lists/*
WORKDIR /sdk
