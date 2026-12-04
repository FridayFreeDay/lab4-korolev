#!/usr/bin/env bash

set -e

variant=${1:-${VARIANT}}
deployment=${2:-${DEPLOYMENT_NAME}}
namespace=${3:-${NAMESPACE}}

[[ -z $namespace ]] && namespace="default"

path=$(dirname "$0")

# Окно Circuit Breaker в gateway (5 с) + запас на распространение endpoint по нодам.
SERVICE_SETTLE_SECONDS=10

timed() {
  end=$(date +%s)
  dt=$(($end - $1))
  dd=$(($dt / 86400))
  dt2=$(($dt - 86400 * $dd))
  dh=$(($dt2 / 3600))
  dt3=$(($dt2 - 3600 * $dh))
  dm=$(($dt3 / 60))
  ds=$(($dt3 - 60 * $dm))

  LC_NUMERIC=C printf "\nTotal runtime: %02d min %02d seconds\n" "$dm" "$ds"
}

success() {
  newman run \
    --delay-request=100 \
    --folder=success \
    --export-environment "$variant"/postman/environment.json \
    --environment "$variant"/postman/environment.json \
    "$variant"/postman/collection.json
}

step() {
  local step=$1
  [[ $((step % 2)) -eq 0 ]] && replicas=1 || replicas=0

  printf "=== Step %d: scale %s to %s ===\n" "$step" "$deployment" "$replicas"

  kubectl scale deployment "$deployment" -n "$namespace" --replicas "$replicas"

  # В ЛР3 после `docker compose start` стоял wait-for.sh; здесь то же через kubectl:
  # остановка — ждём, пока под удалится (иначе он ещё отвечает и fallback не проверяется),
  # запуск — ждём, пока новый под пройдёт readinessProbe.
  if [[ $replicas -eq 0 ]]; then
    kubectl wait pod -n "$namespace" -l app.kubernetes.io/name="$deployment" --for=delete --timeout=120s
  else
    kubectl rollout status deployment "$deployment" -n "$namespace" --timeout=120s
    # Под готов, но kube-proxy прописывает его endpoint на нодах с задержкой ~1–2 с.
    # Если в это окно gateway повторит отложенный запрос (retry-очередь), он получит
    # connection refused и снова откроет Circuit Breaker на 5 с. Ждём endpoint и
    # дольше окна breaker, чтобы step начинался с уже доступного сервиса.
    kubectl wait endpoints "$deployment" -n "$namespace" \
      --for=jsonpath='{.subsets[0].addresses[0].ip}' --timeout=60s
    sleep "$SERVICE_SETTLE_SECONDS"
  fi

  newman run \
    --delay-request=100 \
    --folder=step"$step" \
    --export-environment "$variant"/postman/environment.json \
    --environment "$variant"/postman/environment.json \
    "$variant"/postman/collection.json

  printf "=== Step %d completed ===\n" "$step"
}

start=$(date +%s)
trap 'timed $start' EXIT

printf "=== Start test scenario ===\n"

# success execute
success

# stop service
step 1

# start service
step 2

# stop service
step 3

# start service
step 4