# Use Google's public mirror of Docker Official Images. The build containers receive the signing key, so keep their verified upstream digests.
image_prefix=mirror.gcr.io/library
ubuntu_image=$image_prefix/ubuntu@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
arch_image=$image_prefix/archlinux@sha256:949ecb1661609ab7e8f6854ba03efd62792e7a796313738e94b040c095c20d91
