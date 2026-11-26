#!/bin/bash
# Manual build + push (normally the app pipeline does this). Usage: ./app/build.sh <tag>
set -euo pipefail
TAG=${1:?usage: build.sh <tag>}
REG=519956515893.dkr.ecr.eu-central-1.amazonaws.com
DIR="$(cd "$(dirname "$0")" && pwd)"
TMP=$(mktemp -d); cp -r "$DIR/frontend" "$DIR/api" "$TMP/"
sed -i "s/__VERSION__/$TAG/" "$TMP/frontend/index.html"
aws ecr get-login-password --region eu-central-1 | docker login --username AWS --password-stdin $REG
for s in frontend api; do
  docker build -t $REG/cs3/$s:$TAG "$TMP/$s"
  docker push $REG/cs3/$s:$TAG
done
rm -rf "$TMP"
