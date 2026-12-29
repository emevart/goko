#!/usr/bin/env bash
# Собрать образы Гоко и сложить их вместе с чужими (HAProxy, LiveKit) в один архив: общая машина ничего не собирает и не
# скачивает из реестров. Зовут workflow Images и проверка в CI; на общей машине архив загружает remote.sh images.
#   images.sh <полный SHA коммита> <куда положить images.tar.gz>
set -euo pipefail
tag=$1 out=$2
[[ $tag =~ ^[0-9a-f]{40}$ ]] || { echo "[X] images: нужен полный SHA" >&2; exit 2; }
cd "$(dirname "$0")/../.."
names=()
for app in game-server go-engine voice-agent; do
  docker build --platform linux/amd64 --label "org.opencontainers.image.revision=$tag" -t "goko-$app:$tag" -f "apps/$app/Dockerfile" .
  names+=("goko-$app:$tag")
done
while read -r name; do docker pull --quiet --platform linux/amd64 "$name"; names+=("$name"); done \
  < <(sed -n 's/^    image: \([a-z][^$]*\)$/\1/p' infra/shared/docker-compose.yml)
docker save "${names[@]}" | gzip -1 > "$out"
ls -l "$out"
