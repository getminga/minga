# The signing containers receive the private key. Both registries must serve these exact upstream manifests.
ubuntu_image=ubuntu@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
arch_image=archlinux@sha256:949ecb1661609ab7e8f6854ba03efd62792e7a796313738e94b040c095c20d91

# Reuse a local image from either registry, including the ones already pulled for signing. Google's cache can miss, so fall back to Public ECR without ever contacting Docker Hub.
repository_image() {
  local name=$1 image
  local -a mirrors=("mirror.gcr.io/library/$name" "public.ecr.aws/docker/library/$name")

  for image in "${mirrors[@]}"; do
    if [[ $(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image" 2>/dev/null) == linux/amd64 ]]; then
      printf '%s\n' "$image"
      return
    fi
  done

  for image in "${mirrors[@]}"; do
    if docker pull --platform linux/amd64 "$image" >&2; then
      printf '%s\n' "$image"
      return
    fi
  done

  printf 'Could not pull %s from either public registry\n' "$name" >&2
  return 1
}
