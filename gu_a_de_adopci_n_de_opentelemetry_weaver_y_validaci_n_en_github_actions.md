# Guía de Adopción End-to-End: OpenTelemetry Weaver (Schema-as-Code Bancario) hasta GitHub Actions

## 1. Propósito y Alcance

Esta guía establece el procedimiento operativo paso a paso para implementar el repositorio **`bank-telemetry-registry`** desde cero, verificar localmente las políticas de cumplimiento **PCI-DSS / PII**, generar automáticamente las configuraciones del **OpenTelemetry Collector** y el catálogo corporativo, y validar el ciclo completo de gobierno en **GitHub Actions**.

Al finalizar esta guía contarás con:
* Un repositorio Git estructurado bajo el estándar **Schema-as-Code** de OpenTelemetry Weaver.
* Validación local funcionando para esquemas estáticos (`check`), generación de artefactos (`generate`) y auditoría de logs en vivo (`live-check`).
* Un pipeline de **GitHub Actions** protegido con *Branch Protection Rules* que bloquea fugas de PII, campos fuera de estándar y cambios incompatibles (*breaking changes*) antes de llegar a producción.

---

## 2. Prerrequisitos del Entorno Local

Antes de ensamblar el repositorio, instala y verifica las siguientes herramientas en tu estación de trabajo (Linux, macOS o Windows con WSL2/Git Bash):

| Herramienta | Versión recomendada | Propósito | Comando de verificación |
| :--- | :--- | :--- | :--- |
| **Git** | 2.40+ | Control de versiones y push a GitHub. | `git --version` |
| **OpenTelemetry Weaver** | Última estable | Validación de esquemas, políticas Rego, `generate` y `live-check`. | `weaver --version` |
| **Docker** (o Podman) | 24.0+ | Validar la sintaxis real de los archivos del OTel Collector generados. | `docker --version` |
| **VS Code + Extensión YAML** | Red Hat YAML | Autocompletado y validación en tiempo real vía `# yaml-language-server`. | Abrir cualquier `.yaml` en `model/` |

### Instalación rápida de OpenTelemetry Weaver CLI

* **Linux / macOS (script oficial):**
  ```bash
  curl --proto '=https' --tlsv1.2 -LsSf https://github.com/open-telemetry/weaver/releases/latest/download/weaver-installer.sh | sh
  ```
* **macOS (Homebrew):**
  ```bash
  brew install weaver
  ```
* **Alternativa sin instalación local (Contenedor Docker):**
  Si no puedes instalar binarios en tu equipo corporativo, usa la imagen oficial montando el directorio actual:
  ```bash
  docker run --rm -v "$(pwd):/workspace" -w /workspace otel/weaver:latest --version
  ```

> **Verificación:** Ejecuta `weaver --version`. Debe devolver el número de versión instalada sin errores de PATH.

---

## 3. Fase 1: Inicialización y Ensamblaje del Repositorio

### Paso 1.1: Crear el repositorio local y ubicar los artefactos
Crea la carpeta raíz del proyecto, inicializa Git y descomprime los paquetes generados (`bank_weaver_policies.zip`, `bank_weaver_templates.zip` y `bank_weaver_github_actions.zip`) junto con los 4 archivos YAML del modelo:

```bash
mkdir -p bank-telemetry-registry/model
cd bank-telemetry-registry
git init -b main

# Copiar los 4 archivos YAML del diccionario bancario
cp /ruta/descargas/registry_manifest.yaml ./
cp /ruta/descargas/attributes_governance.yaml ./model/
cp /ruta/descargas/attributes_banking.yaml ./model/
cp /ruta/descargas/attributes_audit.yaml ./model/

# Descomprimir políticas Rego, plantillas Jinja2 y workflow de GitHub Actions
unzip -o /ruta/descargas/bank_weaver_policies.zip -d ./
unzip -o /ruta/descargas/bank_weaver_templates.zip -d ./
unzip -o /ruta/descargas/bank_weaver_github_actions.zip -d ./

# Asignar permiso de ejecución al script de pruebas de guardrails
chmod +x tests/run_guardrail_tests.sh
```

### Paso 1.2: Verificar la estructura exacta de directorios
Tu repositorio debe coincidir exactamente con esta estructura para que Weaver y GitHub Actions resuelvan rutas y plantillas correctamente:

```text
bank-telemetry-registry/
├── .github/
│   └── workflows/
│       └── weaver-schema-ci.yml
├── .weaver.toml
├── registry_manifest.yaml
├── model/
│   ├── attributes_governance.yaml
│   ├── attributes_banking.yaml
│   └── attributes_audit.yaml
├── policies/
│   ├── static/
│   │   ├── pci_pii_guardrails.rego
│   │   └── naming_and_governance.rego
│   └── live_check/
│       └── runtime_pii_live_check.rego
├── templates/
│   └── registry/
│       ├── otel-collector/
│       │   ├── weaver.yaml
│       │   ├── otel-collector-gateway.yaml.j2
│       │   └── otel-collector-edge.yaml.j2
│       └── markdown/
│           ├── weaver.yaml
│           └── bank_log_catalog.md.j2
└── tests/
    ├── run_guardrail_tests.sh
    └── live_check_fixtures/
        ├── valid_bank_logs.json
        └── invalid_pii_logs.json
```

### Paso 1.3: Configurar `.gitignore` (recomendado)
Evita subir archivos temporales o compilados accidentalmente al repositorio:

```bash
cat << 'EOF' > .gitignore
generated/
resolved_*.json
*.zip
.DS_Store
EOF
```

### Paso 1.4: Configuración opcional para entornos tras Proxy o sin salida a GitHub (*Air-Gapped*)
* **Si operas detrás de proxy corporativo:** Exporta `HTTP_PROXY` y `HTTPS_PROXY` antes de ejecutar Weaver.
* **Si el runner de CI/CD no tiene acceso a GitHub público:** Pre-descarga los repositorios `semantic-conventions` y `semantic-conventions-mainframe` en una carpeta `.deps/` (o artefacto interno de Nexus/Azure Artifacts) y descomenta las rutas locales dentro de `registry_manifest.yaml`.

> **Verificación:** Ejecuta `find . -maxdepth 4 -not -path '*/.*'` (y `ls -la .github/workflows .weaver.toml`) y confirma que todos los archivos listados en el Paso 1.2 estén presentes.

---

## 4. Fase 2: Validación Estática del Esquema y Políticas Rego (Local)

Antes de subir código a GitHub, valida que el diccionario bancario resuelva correctamente sus dependencias externas y supere todas las reglas de nomenclatura y PCI-DSS/PII.

### Paso 2.1: Ejecutar `weaver registry check` con políticas estáticas
```bash
weaver registry check \
  --registry ./ \
  --policy ./policies/static \
  --future
```

> **Verificación:** El comando debe finalizar con código de salida `0` y sin mensajes de tipo `violation`.

### Paso 2.2: Inspeccionar estadísticas y resolución completa del diccionario
```bash
# Ver conteo de grupos, atributos y estabilidad
weaver registry stats --registry ./

# Validar resolución completa heredando OTel SemConv y Mainframe
weaver registry resolve --registry ./ --format json --output resolved_bank_schema.json
```

> **Verificación:** Confirma que `resolved_bank_schema.json` se genere sin errores de referencias rotas (`ref:`) y muestre los atributos corporativos `bank.*`, `audit.*`, `log.category` y `data.classification`.

### Paso 2.3: Prueba negativa rápida (comprobar que Rego bloquea PII)
Para confirmar que los controles preventivos realmente detienen errores humanos:
1. Agrega temporalmente un atributo prohibido (por ejemplo `id: bank.card.pan`) en `model/attributes_banking.yaml`.
2. Vuelve a ejecutar `weaver registry check --registry ./ --policy ./policies/static --future`.
3. Comprueba que la política `pci_pii_guardrails.rego` aborte con `violation`.
4. Revierte el cambio (`git checkout -- model/attributes_banking.yaml` o elimina el bloque agregado).

---

## 5. Fase 3: Generación y Validación Local de Artefactos (`generate`)

Genera los archivos del **OpenTelemetry Collector** (perfiles Producción y QA) y el catálogo oficial en Markdown directamente desde tu diccionario YAML.

### Paso 3.1: Generar configuraciones del OTel Collector (PROD y QA)
```bash
# Perfil Producción (conserva copia de retención fría en Azure Storage)
weaver registry generate \
  --registry ./ \
  --templates ./templates \
  --param archive_dynatrace_logs_in_storage=true \
  --param allow_unlisted_attributes=true \
  --param azure_storage_container=enterprise-logs-prod \
  otel-collector ./generated/otel-collector-prod

# Perfil QA (lista blanca estricta de atributos)
weaver registry generate \
  --registry ./ \
  --templates ./templates \
  --param archive_dynatrace_logs_in_storage=false \
  --param allow_unlisted_attributes=false \
  --param azure_storage_container=enterprise-logs-qa \
  otel-collector ./generated/otel-collector-qa
```

### Paso 3.2: Generar el diccionario corporativo en Markdown
```bash
weaver registry generate \
  --registry ./ \
  --templates ./templates \
  --param organization_name="Arquitectura y Observabilidad Bancaria" \
  --param schema_version="1.0.0" \
  markdown ./generated/docs
```

### Paso 3.3: Validar los YAML generados contra el binario oficial del OTel Collector
Usa Docker para asegurar que los procesadores OTTL, `filter`, `redaction`, conector `forward` y exportadores (`otlphttp/dynatrace`, `azureblob`) son sintácticamente válidos:

```bash
docker run --rm \
  -e DT_ENV_ID=demo \
  -e DT_LOG_INGEST_TOKEN=dummy \
  -e STORAGE_ACCOUNT=demostorage \
  -v "$(pwd)/generated/otel-collector-prod:/etc/otel:ro" \
  otel/opentelemetry-collector-contrib:latest \
  validate --config=/etc/otel/otel-collector-gateway.yaml

docker run --rm \
  -e OTEL_GATEWAY_ENDPOINT=http://localhost:4317 \
  -v "$(pwd)/generated/otel-collector-prod:/etc/otel:ro" \
  otel/opentelemetry-collector-contrib:latest \
  validate --config=/etc/otel/otel-collector-edge.yaml
```

> **Verificación:** Ambos comandos `validate` deben retornar código de salida `0` sin errores de configuración. Además, abre `generated/docs/bank_log_catalog.md` y verifica que las tablas de contratos y la matriz PII/PCI-DSS estén completas.

---

## 6. Fase 4: Validación en Vivo de Guardrails PII (`live-check`)

Antes de subir el repositorio a GitHub, ejecuta la suite de pruebas que verifica el comportamiento en tiempo real de `policies/live_check/runtime_pii_live_check.rego`.

### Paso 4.1: Ejecutar las pruebas automatizadas (positivas y negativas)
```bash
./tests/run_guardrail_tests.sh
```

Este script ejecuta dos escenarios sobre el motor `weaver registry live-check`:
1. **Prueba positiva (`valid_bank_logs.json`):** Envía un log de error técnico de Mainframe CICS y un log de auditoría PCI-DSS Req. 10.2.2; exige que pasen sin violaciones.
2. **Prueba negativa (`invalid_pii_logs.json`):** Envía una fuga simulada de PAN, CVV, correo electrónico, cuenta sin enmascarar y severidad `DEBUG`; exige que Weaver bloquee el lote con código de salida distinto de `0`.

> **Verificación:** El script debe finalizar imprimiendo éxito en ambos casos y devolviendo código de salida `0`.

### Paso 4.2: Prueba opcional con tráfico OTLP real (`live-check` + `emit`)
Para simular cómo auditarás tus microservicios de OpenShift o AKS en QA:

1. **Terminal 1 (levantar receptor `live-check`):**
   ```bash
   weaver registry live-check \
     --registry ./ \
     --advice-policies ./policies/live_check \
     --input-source otlp \
     --otlp-grpc-port 4317
   ```
2. **Terminal 2 (emitir telemetría de prueba basada en el registro):**
   ```bash
   weaver registry emit --registry ./ --endpoint http://127.0.0.1:4317
   ```
3. Detén la Terminal 1 (`Ctrl+C`) y revisa el reporte consolidado de cobertura y hallazgos.

---

## 7. Fase 5: Configuración del Repositorio en GitHub

### Paso 7.1: Realizar el commit inicial y subir la rama `main`
Asegúrate de preservar el bit ejecutable del script de pruebas en Git (crítico si trabajas desde Windows):

```bash
git add .
git update-index --chmod=+x tests/run_guardrail_tests.sh
git commit -m "feat: inicializar registro bancario Schema-as-Code con OpenTelemetry Weaver"

# Reemplaza con la URL de tu repositorio corporativo en GitHub
git remote add origin https://github.com/<tu-organizacion>/bank-telemetry-registry.git
git push -u origin main
```

### Paso 7.2: Configurar permisos de GitHub Actions
En tu repositorio de GitHub, navega a **Settings -> Actions -> General**:
1. En **Actions permissions**, permite la ejecución de acciones oficiales (o las acciones autorizadas en tu organización Enterprise).
2. En **Workflow permissions**, selecciona **Read and write permissions** (necesario si deseas que el job `detect-breaking-changes` publique comentarios automáticos en los Pull Requests).

### Paso 7.3: Configurar protección de la rama `main` (Quality Gate obligatorio)
Navega a **Settings -> Branches -> Add branch protection rule** (o **Settings -> Rules -> Rulesets**) para la rama `main`:
1. Activa **Require a pull request before merging** (recomendado: mínimo 1 aprobación de Arquitectura y 1 de Seguridad para cambios en `policies/`).
2. Activa **Require status checks to pass before merging** y **Require branches to be up to date before merging**.
3. Tras la primera ejecución del workflow, selecciona como *Status checks* obligatorios:
   * `validate-schema`
   * `detect-breaking-changes`
   * `generate-and-verify-artifacts`
   * `qa-live-check-gate`

### Paso 7.4: Configurar Azure OIDC para publicación de artefactos (Opcional)
Si deseas que el job `publish-release-artifacts` publique automáticamente el catálogo y los archivos del Collector en **Azure Blob Storage** sin secretos estáticos:
1. En **Microsoft Entra ID**, crea una *App Registration* o *User-Assigned Managed Identity* con rol **Storage Blob Data Contributor** sobre el contenedor destino.
2. Agrega una **Federated Credential** para GitHub Actions vinculada a:
   * **Organization / Repository:** `<tu-organizacion>/bank-telemetry-registry`
   * **Entity type:** `Branch` -> `main`
3. En GitHub (**Settings -> Secrets and variables -> Actions**), agrega:
   * `AZURE_CLIENT_ID`
   * `AZURE_TENANT_ID`
   * `AZURE_SUBSCRIPTION_ID`
4. Descomenta el bloque `azure/login@v2` y la carga a Storage en el job `publish-release-artifacts` de `.github/workflows/weaver-schema-ci.yml`.

---

## 8. Fase 6: Validación End-to-End del Workflow en GitHub Actions

Ejecuta tres pruebas controladas para certificar que el gobierno automatizado funciona correctamente de punta a punta.

### Prueba A: Pull Request conforme (Flujo feliz)
1. Crea una rama nueva: `git checkout -b feat/add-swift-bic-attribute`.
2. Agrega un atributo válido en `model/attributes_banking.yaml` (con `brief`, `stability: stable`, `examples` y las `annotations` obligatorias: `data_classification`, `pii`, `pci_dss_scope`, `redaction_strategy`).
3. Haz commit, push y abre un **Pull Request** contra `main`.
4. Abre la pestaña **Actions** del repositorio y verifica la ejecución secuencial:
   * **`validate-schema`:** Verde. Revisa el *Job Summary* para ver las estadísticas de `weaver registry stats`.
   * **`detect-breaking-changes`:** Verde. Verifica el comentario automático en el PR mostrando únicamente el nuevo atributo agregado (*non-breaking*).
   * **`generate-and-verify-artifacts`:** Verde. Confirma que los archivos `otel-collector-gateway.yaml` (PROD/QA), `otel-collector-edge.yaml` y `bank_log_catalog.md` se hayan generado y validado en Docker.
   * **`qa-live-check-gate`:** Verde. Verifica el paso de `run_guardrail_tests.sh` y la sesión OTLP efímera (`weaver-live-check-start` / `emit` / `stop`).

### Prueba B: Pull Request con violación PCI/PII o Breaking Change (Prueba de bloqueo)
1. Crea una rama de prueba: `git checkout -b test/verify-pci-guardrail`.
2. Modifica `model/attributes_banking.yaml` de dos formas:
   * Agrega un campo prohibido `bank.card.cvv` o elimina la anotación `pii` de un campo existente.
   * Renombra un atributo estable ya existente (ej. `bank.payment.uetr`).
3. Abre un **Pull Request** contra `main`.
4. **Verificación obligatoria:**
   * `validate-schema` debe fallar en rojo y mostrar **anotaciones inline** sobre las líneas exactas del archivo en la pestaña *Files changed* del PR.
   * `detect-breaking-changes` debe reportar la eliminación/renombre del atributo estable.
   * El botón **Merge pull request** debe quedar bloqueado por la regla de protección de rama.
5. Cierra el PR y elimina la rama `test/verify-pci-guardrail`.

### Prueba C: Merge a `main` y generación de Release Bundle
1. Aprueba y fusiona (*Merge*) el Pull Request válido de la **Prueba A** hacia `main`.
2. Verifica que en la ejecución sobre `main` se dispare el quinto job: **`publish-release-artifacts`**.
3. Descarga desde la sección **Artifacts** del workflow el paquete empaquetado (`weaver registry package`), los YAML del Collector listos para GitOps (ArgoCD/Flux) y el catálogo `bank_log_catalog.md`.

---

## 9. Resolución de Problemas Comunes (Troubleshooting)

| Síntoma / Error | Causa más probable | Solución y verificación |
| :--- | :--- | :--- |
| **`Permission denied` al ejecutar `tests/run_guardrail_tests.sh` en GitHub Actions** | El archivo se commiteó desde Windows sin el bit de ejecución `+x`. | Ejecuta `git update-index --chmod=+x tests/run_guardrail_tests.sh`, haz commit y push. Verifica con `git ls-files --stage tests/run_guardrail_tests.sh` (debe mostrar modo `100755`). |
| **Fallo al descargar dependencias de `registry_manifest.yaml`** | Firewall/Proxy corporativo bloquea descargas ZIP desde GitHub o el tag de `semantic-conventions` cambió. | Configura `HTTPS_PROXY` en el runner o usa el modo *air-gapped* pre-descargando las dependencias en `.deps/` y apuntando `registry_path` localmente. |
| **`validate` del Collector falla en Docker por variables vacías** | Una variable `${VAR}` nueva en la plantilla `.j2` no está declarada en el comando `docker run -e ...` del workflow. | Agrega el flag `-e NOMBRE_VAR=dummy` en el paso de validación de `.github/workflows/weaver-schema-ci.yml`. |
| **El job `detect-breaking-changes` no puede comentar el PR** | Falta permiso `pull-requests: write` o el PR proviene de un *fork* externo. | Verifica `permissions` en el YAML del workflow y habilita *Read and write permissions* en **Settings -> Actions -> General**. |
| **`live-check` reporta violación inesperada en un atributo válido** | El atributo existe en `model/` pero su formato no coincide con `validation_regex` o falta `log.category`. | Inspecciona el campo `advice_context` en la salida JSON del `live-check` para ver la regla exacta de `runtime_pii_live_check.rego` que se activó. |

---

## 10. Plan de Adopción Progresiva en el Banco (4 Olas)

Para minimizar fricción con los equipos de desarrollo y operaciones, adopta el repositorio de forma gradual:

1. **Ola 1 — Piloto Controlado (Semanas 1–2):** Activa el repositorio `bank-telemetry-registry` y el workflow en GitHub con 1–2 microservicios críticos de **OpenShift** o **AKS**. Despliega el OTel Collector generado en QA con `allow_unlisted_attributes=true` (modo observador) y mide el indicador `bank.schema.compliance`.
2. **Ola 2 — Integración en QA de Aplicaciones (Semanas 3–5):** Conecta las pruebas de integración de los microservicios al receptor `weaver registry live-check` en QA para eliminar atributos fuera de catálogo y fugas de PII antes de producción.
3. **Ola 3 — Estandarización de Mainframe z/OS y Legados (Semanas 6–8):** Normaliza las salidas de CICS/IMS/MQ/SYSLOG en el **OTel Collector Gateway** mapeándolas al contrato `bank.log.technical.error` y valida la salida normalizada con `live-check`.
4. **Ola 4 — Cumplimiento Estricto en Producción (Semana 9+):** Activa alertas en **Dynatrace** ante cualquier evento `bank.pii.redacted == true` (para remediación *Shift-Left*), cambia `allow_unlisted_attributes=false` en los dominios maduros y consolida la auditoría periódica sobre **Azure Storage Account** (WORM / Microsoft Purview).