#!/usr/bin/env bash
set -euo pipefail

echo "=== [1/2] Prueba POSITIVA: Logs conformes (Mainframe + Auditoría PCI-DSS) ==="
weaver registry live-check \
  --registry ./ \
  --advice-policies ./policies/live_check \
  --input-source ./tests/live_check_fixtures/valid_bank_logs.json \
  --input-format json \
  --fail-on violation

echo "[OK] Los logs conformes pasaron el live-check sin violaciones."

echo ""
echo "=== [2/2] Prueba NEGATIVA: Verificando bloqueo de fuga PAN, CVV, email y DEBUG ==="
set +e
weaver registry live-check \
  --registry ./ \
  --advice-policies ./policies/live_check \
  --input-source ./tests/live_check_fixtures/invalid_pii_logs.json \
  --input-format json \
  --fail-on violation
EXIT_CODE=$?
set -e

if [[ "${EXIT_CODE}" -eq 0 ]]; then
  echo "[ERROR] La prueba negativa NO detectó las violaciones de PII/PCI/DEBUG. Revisar ./policies/live_check." >&2
  exit 1
fi

echo "[OK] Las políticas Rego bloquearon correctamente las fugas simuladas (exit code: ${EXIT_CODE})."
