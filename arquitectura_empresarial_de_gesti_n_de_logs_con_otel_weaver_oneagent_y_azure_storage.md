# Arquitectura Empresarial: Gestión y Gobierno de Logs con OpenTelemetry Collector, Weaver, Dynatrace OneAgent y Azure Storage

## 1. Resumen Ejecutivo

Esta arquitectura define el estándar empresarial para centralizar, gobernar, sanitizar y enrutar logs provenientes de un ecosistema tecnológico heterogéneo (**On-Premise, Cloud, servicios de integración en OpenShift y Mainframe z/OS**).

La solución adopta un enfoque de **Observability by Design (*Shift-Left*)** combinando tres pilares complementarios:
1. **Dynatrace OneAgent:** Instrumentación profunda (APM, trazas *PurePath* e inyección automática de contexto de trazas en los logs locales).
2. **OpenTelemetry Collector (Edge + Gateway):** Plano central de recolección, descarte temprano de ruido (`DEBUG`/`NONE`), enmascaramiento de información sensible (PII/PCI) y enrutamiento dual basado en reglas.
3. **OpenTelemetry Weaver:** Motor de gobierno *Schema-as-Code* que mantiene vivo el diccionario corporativo de campos, valida políticas de privacidad en CI/CD y audita los logs reales en QA antes de pasar a producción.

El resultado optimiza costos de observabilidad enviando a **Dynatrace** únicamente **logs técnicos de `WARN`, `ERROR` y `FATAL`**, mientras almacena de forma segura y económica el resto de los logs retenidos (`INFO`, auditoría y negocio) en **Azure Storage Account**.

---

## 2. Sinergia y Separación de Responsabilidades

Para evitar doble ingesta, sobrecostos en Dynatrace (DPS/DDUs) y brechas de seguridad, cada herramienta opera bajo un rol estrictamente delimitado:

| Herramienta | Rol Principal | Responsabilidades Específicas |
| :--- | :--- | :--- |
| **Dynatrace OneAgent** | **Instrumentación y Correlación** | • Captura trazas distribuidas (*PurePath*) y métricas de host, procesos, OpenShift y Mainframe (`zDC`/`zLocal`).<br>• **Log Enrichment activado:** inyecta `dt.trace_id` y `dt.span_id` en los logs de las aplicaciones.<br>• **Ingesta directa de logs deshabilitada** (o bloqueada por regla *Do not ingest*) para forzar el paso obligatorio por el plano de gobierno. |
| **OpenTelemetry Collector** | **Gobierno, Sanitización y Enrutamiento** | • Recolección heterogénea (OpenShift, VMs, Mainframe vía Kafka/Syslog).<br>• **Descarte inmediato** de logs `DEBUG`, `TRACE` y `NONE`.<br>• Enmascaramiento determinístico de PII/PCI y credenciales.<br>• **Enrutamiento dual:** técnicos `WARN`/`ERROR`/`FATAL` $\rightarrow$ Dynatrace; resto $\rightarrow$ Azure Storage Account. |
| **OpenTelemetry Weaver** | **Catálogo Vivo y Validación (*Shift-Left*)** | • Fuente única de verdad del diccionario de campos en YAML.<br>• Genera documentación, constantes de código y reglas del Collector.<br>• Valida políticas Rego en Pull Requests (`check`/`diff`) y audita logs reales en QA (`live-check`) para detectar fugas de PII o campos fuera de catálogo. |

---

## 3. Diagrama de Arquitectura End-to-End

```text
                    ┌──────────────────────────────────────────────────────────┐
                    │         PLANO DE GOBIERNO (OpenTelemetry Weaver)         │
                    │  • Registro YAML (Diccionario Corporativo + OTel SemConv)│
                    │  • Políticas Rego (PII / Naming) & CI/CD live-check (QA) │
                    │  • Generación automática: Docs + SDKs + Reglas Collector │
                    └────────────────────────────┬─────────────────────────────┘
                                                 │ (Contratos y Reglas OTTL)
                                                 ▼
[ORÍGENES HETEROGÉNEOS]            [CAPA EDGE / RECOLECCIÓN]             [CAPA GATEWAY / GOBIERNO]
                                                                         (OTel Collector Gateway)
┌───────────────────────────┐
│ OpenShift (Integraciones) │─▶ OTel DaemonSet (Drop DEBUG/NONE) ─┐
│ (OneAgent Enrich + Pods)  │                                     │      ┌─────────────────────────────────┐
├───────────────────────────┤                                     │      │ 1. Parsing y Normalización      │
│ On-Premise & Cloud VMs    │─▶ OTel Agent Local (Drop DEBUG/NONE)┼(OTLP)│    (Diccionario Corporativo)    │
│ (OneAgent Enrich + Files) │                                     │  ──▶ │ 2. Sanitización PII/PCI (OTTL)  │
├───────────────────────────┤                                     │      │ 3. Validación schema.compliance │
│ Mainframe z/OS            │─▶ Z CDP / Ironstream / Syslog ──────┘      │ 4. Enrutamiento Dual            │
│ (CICS, IMS, MQ, SYSLOG)   │   (vía Kafka / Syslog TLS)                 └────────┬───────────────┬────────┘
└───────────────────────────┘                                                     │               │
                                         ┌────────────────────────────────────────┘               └────────────────────────────────┐
                                         ▼ (Solo Técnicos: WARN / ERROR / FATAL)                                                   ▼ (INFO, Auditoría, Negocio y
                        ┌─────────────────────────────────┐                                                       ┌─────────────────────────────────┐
                        │     Dynatrace (Grail / OTLP)    │                                                       │   Azure Storage Account (Blob)  │
                        │ • Observabilidad y alertas AI   │                                                       │ • Autenticación: OIDC / MSI     │
                        │ • Correlación con PurePaths     │                                                       │ • Red: Private Endpoint         │
                        │ • OpenPipeline (respaldo PII)   │                                                       │ • Cifrado: CMK (Key Vault)      │
                        └─────────────────────────────────┘                                                       │ • Lifecycle: Hot -> Cool -> Arch│
                                                                                                                  └─────────────────────────────────┘
```

---

## 4. Estrategia de Integración por Plataforma de Origen

* **OpenShift (Servicios de Integración):** Despliegue del *Red Hat OpenTelemetry Operator* con un **Collector DaemonSet** que lee `/var/log/pods` e inyecta metadatos (`k8s.namespace.name`, `k8s.pod.name`, `k8s.deployment.name`). El descarte de `DEBUG` y `NONE` se ejecuta en el borde para evitar tráfico innecesario. OneAgent corre en paralelo para APM y enriquecimiento de `trace_id`.
* **Servidores On-Premise y Cloud (VMs):** Agente OTel Collector ligero con receptores `filelog` (Linux) o `windowseventlog` (Windows). OneAgent enriquece los archivos locales con contexto de traza antes de que el Collector los lea y envíe por OTLP/TLS al Gateway.
* **Mainframe (z/OS):** OneAgent for z/OS (`zDC`/`zLocal`) captura trazas de CICS, IMS y MQ. Los logs (`SYSLOG`, `MSGUSR`, `SMF`) se extraen mediante IBM Z Common Data Provider, Precisely Ironstream o Syslog-ng sobre TLS hacia un tópico de **Kafka** (buffer de resiliencia), desde donde el **OTel Collector Gateway** los consume, parsea y normaliza al diccionario corporativo.

---

## 5. Reglas de Filtrado, Enrutamiento Dual y Control de Costos

El enrutamiento se rige por la escala numérica estándar de OpenTelemetry (`severity_number`: 0–24) y el atributo obligatorio `log.category`:

| Nivel en Origen | `severity_number` (OTel) | Acción en Edge / Gateway | Destino Final |
| :--- | :--- | :--- | :--- |
| **`NONE` / Sin nivel / Vacío** | `0` (`UNSPECIFIED`) | **Eliminar (`DROP`)** en Edge y Gateway | Ninguno (descartado) |
| **`TRACE` / `DEBUG`** | `1` – `8` | **Eliminar (`DROP`)** en Edge y Gateway | Ninguno (descartado) |
| **`INFO` / Auditoría / Negocio** | `9` – `12` (o `log.category != "technical"`) | Sanitizar PII + Normalizar esquema | **Azure Storage Account** |
| **`WARN` / `ERROR` / `FATAL` (Técnicos)** | `13` – `24` y `log.category == "technical"` | Sanitizar PII + Correlacionar traza | **Dynatrace** *(copia opcional en Storage si auditoría exige retención histórica unificada)* |

---

## 6. Diccionario Corporativo y Gobierno con OpenTelemetry Weaver

El catálogo corporativo se define como código en Git extendiendo las **OpenTelemetry Semantic Conventions** y alineándose con el **Dynatrace Semantic Dictionary**.

### 6.1. Esquema Canónico de Campos

| Dominio | Atributo (Campo) | Obligatorio | Tipo | Descripción / Valores Permitidos |
| :--- | :--- | :--- | :--- | :--- |
| **Identidad** | `timestamp` | Sí | ISO-8601 UTC | Fecha y hora normalizada en UTC. |
| | `severity_text` / `severity_number` | Sí | String / Int | `INFO`, `WARN`, `ERROR`, `FATAL` (9–24). |
| | `log.category` | Sí | Enum | `technical`, `audit`, `business`, `security`. |
| **Servicio** | `service.name` | Sí | String | Nombre canónico según CMDB (ej. `pagos-integracion-api`). |
| | `service.version` | Sí | String | Versión semántica desplegada. |
| | `deployment.environment.name` | Sí | Enum | `prod`, `qa`, `dev`, `uat`. |
| **Correlación** | `trace_id` / `span_id` | Condicional | Hex String | Inyectados por OneAgent u OTel SDK. |
| | `correlation.id` | Recomendado | UUID | Identificador funcional que cruza OpenShift, Cloud y Mainframe. |
| **Infraestructura** | `host.name` / `cloud.platform` | Sí | String / Enum | Host/LPAR y plataforma (`azure_aks`, `openshift`, `onprem_vm`, `mainframe_zos`). |
| | `k8s.namespace.name` / `k8s.pod.name` | Si OCP/AKS | String | Metadatos inyectados por `k8sattributes`. |
| | `mainframe.lpar` / `mainframe.subsystem` | Si z/OS | String | LPAR y subsistema (`CICS`, `IMS`, `MQ`, `BATCH`). |
| **Diagnóstico** | `error.type` / `error.code` | Si Error | String | Código de excepción o código técnico interno. |
| | `message` (`body`) | Sí | String | Mensaje técnico sanitizado libre de PII. |
| **Gobierno** | `data.classification` | Sí | Enum | `public`, `internal`, `confidential_masked`. |
| | `schema.compliance` | Automático | Boolean | Etiqueta generada por el Gateway (`true`/`false`). |

### 6.2. Flujo Operativo CI/CD con Weaver

1. **Validación estática en PR (`weaver registry check`):** Exige mediante políticas Rego que todo campo nuevo tenga tipo, descripción y clasificación de privacidad (`pii: true/false`).
2. **Control de compatibilidad (`weaver registry diff`):** Bloquea *breaking changes* que puedan romper consultas DQL o alertas en Dynatrace.
3. **Generación automática (`weaver registry generate`):** Compila el catálogo oficial en Markdown/HTML, constantes de código para desarrolladores y los bloques de sanitización del OTel Collector mediante plantillas Jinja2.
4. **Auditoría en vivo en QA (`weaver registry live-check`):** Recibe tráfico OTLP real de OpenShift, Cloud y la salida normalizada de Mainframe en QA, fallando el pipeline si detecta campos obligatorios ausentes o fugas de PII.

---

## 7. Mitigación de Información Sensible (Defensa en Profundidad)

La protección de datos sensibles (PII, PCI-DSS, credenciales) opera en **tres capas independientes** antes y después de la bifurcación hacia destinos:

1. **Capa 1 — Prevención en Desarrollo y QA (OpenTelemetry Weaver):** Políticas Rego bloquean atributos sensibles sin estrategia de redacción y `live-check` detecta exposiciones antes de llegar a producción.
2. **Capa 2 — Sanitización Determinística en OTel Collector Gateway (Obligatoria):**
   * Procesador `transform` (OTTL) enmascara tarjetas de crédito (PAN), documentos de identidad (DNI/RUC/SSN), correos electrónicos, teléfonos y tokens JWT/Bearer en `body` y `attributes` (`[REDACTED_*]` o hash SHA-256).
   * Procesador `redaction` elimina valores asociados a llaves sensibles (`password`, `secret`, `cvv`, `pin`, `api_key`, `authorization`).
3. **Capa 3 — Guardrail Secundario en Dynatrace (OpenPipeline):** Reglas de enmascaramiento de respaldo en Grail antes de persistir cualquier registro técnico.

---

## 8. Configuración de Referencia

### 8.1. Extracto del Registro Corporativo en Weaver (`registry/enterprise_logs.yaml`)

```yaml
groups:
  - id: registry.enterprise.log
    type: attribute_group
    brief: "Atributos corporativos obligatorios para gobierno y enrutamiento de logs."
    attributes:
      - id: log.category
        type:
          members:
            - id: technical
              value: "technical"
              brief: "Logs técnicos elegibles para Dynatrace si son WARN/ERROR/FATAL."
            - id: audit
              value: "audit"
              brief: "Logs de auditoría enrutados a Azure Storage."
            - id: business
              value: "business"
              brief: "Eventos funcionales almacenados en Azure Storage."
        stability: stable
        requirement_level: required
      - id: enterprise.customer.document_id
        type: string
        stability: stable
        brief: "Documento de identidad del cliente (prohibido en texto plano)."
        annotations:
          pii: true
          redaction_strategy: "sha256_hash"
```

### 8.2. Pipeline del OTel Collector Gateway (`otel-collector-config.yaml`)

```yaml
receivers:
  otlp:
    protocols:
      grpc:
      http:
  kafka:
    brokers: ["kafka-corp:9093"]
    topic: "enterprise-logs-raw"

processors:
  memory_limiter:
    check_interval: 1s
    limit_percentage: 75

  # 1. Eliminar DEBUG, TRACE y NONE
  filter/drop_debug_and_none:
    error_mode: ignore
    logs:
      log_record:
        - 'severity_number <= 8'
        - 'IsMatch(severity_text, "(?i)^(debug|trace|none|)$")'

  # 2. Sanitización PII / PCI y validación de esquema (generable vía Weaver)
  transform/sanitize_pii:
    error_mode: ignore
    log_statements:
      - context: log
        statements:
          - replace_pattern(body, "\\b(?:\\d[ -]*?){13,19}\\b", "[REDACTED_PAN]")
          - replace_pattern(body, "[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}", "[REDACTED_EMAIL]")
          - replace_pattern(body, "(?i)(bearer\\s+|eyJ)[A-Za-z0-9\\-_=]+\\.[A-Za-z0-9\\-_=]+\\.?[A-Za-z0-9\\-_.+/=]*", "[REDACTED_TOKEN]")
          - set(attributes["schema.compliance"], "true") where resource.attributes["service.name"] != nil and attributes["log.category"] != nil
          - set(attributes["schema.compliance"], "false") where attributes["schema.compliance"] == nil

  redaction/sensitive_keys:
    allow_all_keys: true
    blocked_values:
      - "(?i)(password|api_key|secret|cvv|pin)\\s*[:=]\\s*\\S+"

  # 3. Filtros de enrutamiento dual
  filter/only_dynatrace_errors_warns:
    error_mode: ignore
    logs:
      log_record:
        - 'severity_number < 13'
        - 'attributes["log.category"] != "technical"'

  batch:
    send_batch_size: 4096
    timeout: 5s

exporters:
  otlphttp/dynatrace:
    endpoint: "https://${DT_ENV_ID}.live.dynatrace.com/api/v2/otlp"
    headers:
      Authorization: "Api-Token ${DT_LOG_INGEST_TOKEN}"

  azureblob:
    url: "https://${STORAGE_ACCOUNT}.blob.core.windows.net"
    container_name: "enterprise-logs"
    auth:
      type: "system_managed_identity" # O Workload Identity (OIDC) en AKS
    blob_name_format:
      logs_path_format: "year=2006/month=01/day=02/hour=15"
      serial_num_range: 10000
    encodings:
      logs: "json"

service:
  pipelines:
    logs/dynatrace:
      receivers: [otlp, kafka]
      processors: [memory_limiter, filter/drop_debug_and_none, transform/sanitize_pii, redaction/sensitive_keys, filter/only_dynatrace_errors_warns, batch]
      exporters: [otlphttp/dynatrace]

    logs/azure_storage:
      receivers: [otlp, kafka]
      processors: [memory_limiter, filter/drop_debug_and_none, transform/sanitize_pii, redaction/sensitive_keys, batch]
      exporters: [azureblob]
```

---

## 9. Seguridad, Redes y Gobierno en Azure Storage Account

* **Identidad sin Secretos:** El OTel Collector Gateway se autentica contra Azure Blob Storage mediante **Microsoft Entra Workload Identity (OIDC)** o **Managed Identity**, con `Allow storage account key access = Disabled`.
* **Aislamiento de Red:** `Public network access = Disabled`; toda la escritura hacia el Storage Account transita por **Private Endpoint** (`privatelink.blob.core.windows.net`).
* **Cifrado e Inmutabilidad:** Cifrado en reposo con **Customer-Managed Keys (CMK)** en Azure Key Vault y políticas de inmutabilidad (**WORM**) para logs de auditoría.
* **Optimización de Costos (*Lifecycle Management*):** Transición automática de bloques JSON comprimidos: *Hot* (30 días) $\rightarrow$ *Cool* (90 días) $\rightarrow$ *Archive* (1 a 5 años según normativa).

---

## 10. Checklist de Implementación

1. **[Gobierno / Weaver]** Crear el repositorio Git del registro semántico corporativo, configurar políticas Rego de PII y publicar el catálogo autogenerado.
2. **[OneAgent]** Activar *Log Enrichment* en OpenShift, Cloud y On-Premise, y deshabilitar la ingesta directa de logs hacia Dynatrace.
3. **[Ingesta / Gateway]** Desplegar el **OTel Collector Gateway** (con alta disponibilidad y buffer Kafka para Mainframe/OpenShift) y los **OTel Edge Collectors** descartando `DEBUG` y `NONE`.
4. **[Destinos]** Configurar el Storage Account con Private Endpoint, OIDC y *Lifecycle Management*, y habilitar las reglas de respaldo en **Dynatrace OpenPipeline**.
5. **[Validación QA]** Ejecutar `weaver registry live-check` sobre tráfico real de OpenShift, Cloud y Mainframe para certificar cumplimiento del diccionario y ausencia de fugas de PII antes del pase a producción.