#!/usr/bin/env bash
# ==============================================================================
# Verificación en vivo desde AKS Observabilidad:
#   1. Confirma que <storage>.blob.core.windows.net resuelve a una IP privada RFC1918
#      (a través de privatelink.blob.core.windows.net) y NO a una IP pública.
#   2. Verifica apertura TCP 443 hacia la IP privada del Private Endpoint.
#   3. Inspecciona NO_PROXY en el pod del OTel Collector Gateway.
# ==============================================================================
set -euo pipefail

NAMESPACE="${1:-observability-gateway}"
STORAGE_ACCOUNT="${2:-stbanklogsprod01}"
FQDN="${STORAGE_ACCOUNT}.blob.core.windows.net"

echo "=== [1/3] Validando resolución DNS privada desde namespace '${NAMESPACE}' ==="
RESOLVED_LINE="$(kubectl -n "${NAMESPACE}" run pe-dns-check --rm -i --restart=Never \
  --image=mcr.microsoft.com/cbl-mariner/base/core:2.0 -- \
  bash -c "getent hosts ${FQDN}" | tail -n 1)"

echo "Resultado getent: ${RESOLVED_LINE}"
RESOLVED_IP="$(echo "${RESOLVED_LINE}" | awk '{print $1}')"

if [[ ! "${RESOLVED_IP}" =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|192\.168\.) ]]; then
  echo "[ERROR] ${FQDN} resolvió a una IP PÚBLICA (${RESOLVED_IP}). Revisar Private DNS Zone / Conditional Forwarder." >&2
  exit 1
fi
echo "[OK] ${FQDN} resuelve correctamente a IP privada: ${RESOLVED_IP}"

echo ""
echo "=== [2/3] Validando conectividad TCP 443 al Private Endpoint (${RESOLVED_IP}) ==="
kubectl -n "${NAMESPACE}" run pe-tcp-check --rm -i --restart=Never \
  --image=mcr.microsoft.com/cbl-mariner/base/core:2.0 -- \
  bash -c "timeout 5 bash -c '</dev/tcp/${RESOLVED_IP}/443' && echo '[OK] Puerto 443 accesible en Private Endpoint'"

echo ""
echo "=== [3/3] Verificando variable NO_PROXY en pods de otel-collector-gateway ==="
kubectl -n "${NAMESPACE}" get deployment otel-collector-gateway \
  -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="NO_PROXY")].value}{"\n"}'
