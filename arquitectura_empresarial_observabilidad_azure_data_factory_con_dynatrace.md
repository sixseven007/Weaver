# Arquitectura Empresarial: Observabilidad End-to-End de Azure Data Factory (ADF) con Dynatrace

## 1. Resumen Ejecutivo

Esta arquitectura establece el estándar empresarial para implementar observabilidad integral (**métricas, logs de ejecución y trazabilidad de procesos ETL/ELT**) sobre **Azure Data Factory (ADF)** utilizando **Dynatrace** como plataforma central de monitoreo y análisis.

Dado que Azure Data Factory es un servicio PaaS de orquestación de datos sin acceso al sistema operativo subyacente (lo que impide instalar agentes tradicionales como OneAgent), la arquitectura combina la **telemetría nativa de Azure Monitor** (métricas de plataforma y *Diagnostic Settings* vía Event Hubs) con **eventos personalizados de trazabilidad y negocio** enviados hacia Dynatrace mediante **OpenTelemetry / Business Events** desde las actividades de pipeline o los servicios ejecutores (*Azure Functions*, *AKS*, *Databricks*).

---

## 2. Diagrama de Arquitectura y Flujos de Telemetría

La solución se organiza en **tres flujos desacoplados** que convergen en Dynatrace para correlacionar el estado de la infraestructura de datos con el flujo de negocio:

```text
                [Triggers: Schedule / Tumbling Window / Event Grid]
                                        │
                                        ▼
                ┌───────────────────────────────────────────────┐
                │            Azure Data Factory (ADF)           │
                │  ┌─────────────────────────────────────────┐  │
                │  │  Pipelines / Activities / Data Flows    │  │
                │  │  + Integration Runtime (Azure / SHIR)   │  │
                │  └───────┬─────────────────────────┬───────┘  │
                └──────────┼─────────────────────────┼──────────┘
                           │                         │
         ┌─────────────────┼─────────────┐           │ (3) Trazabilidad End-to-End
         │ (1) Métricas    │ (2) Logs    │           │     - Propagación W3C Headers
         │     Azure       │     Diag.   │           │     - Webhooks / Business Events
         │     Monitor     │     Settings│           ▼
         ▼                 ▼             │   [Backends Ejecutores: AKS / Functions]
[Azure Monitor API] [Azure Event Hubs]   │   (Instrumentados con OneAgent / OTel)
         │                 │             │           │
         │ (Conector)      ▼             │           │
         │          [Dynatrace Log       │           │
         │           Forwarder (AKS)]    │           │
         │                 │             │           │
         └─────────────────┼─────────────┴───────────┘
                           ▼
            ┌─────────────────────────────┐
            │     Dynatrace Platform      │
            │  (Métricas + Logs + Grail)  │
            └─────────────────────────────┘
```

---

## 3. Componentes de la Arquitectura

| Pilar | Componente en Azure | Mecanismo de Recolección / Transporte | Destino en Dynatrace |
| :--- | :--- | :--- | :--- |
| **Métricas de Plataforma e IR** | **Azure Monitor Metrics** (`Microsoft.DataFactory/factories`) | Conector nativo **Azure Monitor Integration** en Dynatrace (autenticado vía Service Principal / Federated Identity). | **Azure Infrastructure Monitoring** (Ejecuciones exitosas/fallidas de pipelines y actividades, consumo de CPU/Memoria en *Integration Runtimes*). |
| **Logs de Pipelines y Actividades** | **ADF Diagnostic Settings** (`PipelineRuns`, `ActivityRuns`, `TriggerRuns`, `SSISPackageEventMessages`) | **Azure Event Hubs** + **Dynatrace Azure Log Forwarder** (desplegado en AKS o Container Apps con Workload Identity). | **Dynatrace Log Management & Analytics** (`/api/v2/logs/ingest` en Grail / DQL con correlación por `RunId`). |
| **Trazabilidad End-to-End (Traces & BizEvents)** | **Propagación W3C** en *Web/Function/AKS Activities* + **Dynatrace Events / OTLP API** | Inyección de `traceparent` en cabeceras HTTP hacia backends instrumentados y reporte de hitos de negocio vía API REST / OTel Collector. | **Distributed Traces (PurePath)** + **Business Analytics / Davis AI** (linaje de ejecución entre ADF, AKS, Functions y Bases de Datos). |

---

## 4. Diseño Detallado por Pilar de Observabilidad

### 4.1. Métricas de Plataforma e Integration Runtimes (Azure Monitor)

* **Objetivo:** Monitorear la salud operativa de la fábrica de datos, tasas de fallo por pipeline y saturación de los nodos de cómputo (*Azure-SSIS IR* o *Self-Hosted Integration Runtime*).
* **Configuración:**
  1. Asignar el rol RBAC **Monitoring Reader** a la identidad de integración de Dynatrace sobre el Resource Group o suscripción donde reside ADF.
  2. Habilitar el proveedor `Microsoft.DataFactory/factories` en la integración de nube de Dynatrace.
  3. Configurar alertas proactivas sobre métricas clave:
     * `PipelineFailedRuns` y `ActivityFailedRuns` (detección inmediata de fallos en cargas batch).
     * `IntegrationRuntimeCpuPercentage` y `IntegrationRuntimeAvailableMemory` (prevención de cuellos de botella en SHIR o Azure IR).

### 4.2. Logs Detallados de Ejecución (`PipelineRuns`, `ActivityRuns`, `TriggerRuns`)

* **Objetivo:** Obtener visibilidad granular de cada ejecución, tiempos de cola (*Queue time*), filas leídas/escritas en actividades *Copy Data*, códigos de error exactos y parámetros de ejecución.
* **Configuración:**
  1. **Diagnostic Settings en ADF:** Configurar el envío continuo hacia un **Azure Event Hubs Namespace** dedicado seleccionando las categorías:
     * `PipelineRuns` (estado global, duración, `RunId`, parámetros).
     * `ActivityRuns` (detalle paso a paso, métricas de transferencia de datos, errores de origen/destino).
     * `TriggerRuns` (auditoría de disparos programados o basados en eventos de Storage).
  2. **Dynatrace Azure Log Forwarder:** Desplegar el contenedor oficial en AKS autenticado mediante **Microsoft Entra Workload Identity (OIDC)** contra Event Hubs para ingerir los registros JSON en tiempo real hacia Dynatrace Grail.
  3. **Dashboards y Consultas DQL:** Crear vistas operativas en Dynatrace agrupando por `pipelineName`, `status`, `runId` y calculando percentiles de duración (`P95`/`P99`) para detectar degradaciones silenciosas en procesos ETL nocturnos.

### 4.3. Trazas Distribuidas y Linaje de Ejecución (*Distributed Traces & Business Events*)

Dado que ADF no cuenta con un SDK nativo de OpenTelemetry embebido, la trazabilidad distribuida se resuelve mediante un **patrón híbrido de correlación**:

1. **Correlación hacia Backends Instrumentados (AKS / Azure Functions / APIM):**
   * Cuando un pipeline de ADF invoca una actividad **Web**, **Azure Function** o **REST**, ADF incluye automáticamente el identificador de ejecución (`@pipeline().RunId`) y permite inyectar cabeceras HTTP personalizadas.
   * Los servicios receptores en **AKS** o **Azure Functions** (instrumentados con OneAgent / OpenTelemetry) capturan el `adf.run_id` y `adf.pipeline_name` como atributos del *Span* activo, uniendo la orquestación de datos con el *PurePath* completo de los microservicios y bases de datos.
2. **Trazabilidad de Hitos de Datos (*Business Events* / OTel Spans):**
   * Para pipelines críticos de negocio (ej. conciliación financiera o cierre diario), se incorpora una actividad reutilizable de notificación al inicio y fin del pipeline (o en la rama *Upon Failure*) que envía un evento estructurado hacia el **OpenTelemetry Collector** interno o el endpoint **Dynatrace Business Events (`/api/v2/bizevents/ingest`)**, registrando volumen de registros procesados, SLA cumplido y estado final.

---

## 5. Seguridad, Redes y Optimización de Costos (DDUs)

* **Aislamiento de Red (Managed VNet & Private Endpoints):**
  * Configurar ADF con **Managed Virtual Network** habilitada y enlazar **Azure Event Hubs**, **Azure Storage** y **Azure Key Vault** mediante **Managed Private Endpoints**.
  * El tráfico de telemetría desde el **Log Forwarder** en AKS hacia Dynatrace SaaS se enruta a través de un **Dynatrace ActiveGate** interno o **Azure Firewall**, manteniendo todo el plano de datos privado.
* **Autenticación sin Credenciales Estáticas:**
  * Utilizar exclusivamente la **Managed Identity** de ADF para leer secretos desde **Azure Key Vault** (como el API Token de Dynatrace si se envían *Business Events* directos).
  * Autenticar el **Dynatrace Log Forwarder** en AKS contra Event Hubs mediante **Workload Identity (OIDC)**.
* **Gobernanza y Optimización de Costos (DDUs):**
  * Filtrar en el **Log Forwarder** o mediante *Log Ingest Rules* en Dynatrace los eventos intermedios redundantes (`InProgress` / `Queued`) en pipelines de alta frecuencia, conservando los estados terminales (`Succeeded`, `Failed`, `Cancelled`) para reducir el consumo de DDUs sin perder trazabilidad completa.

---

## 6. Checklist de Implementación

1. **\[Logs / Event Hubs\]** Crear el Event Hub de telemetría y configurar **Diagnostic Settings** en Azure Data Factory (`PipelineRuns`, `ActivityRuns`, `TriggerRuns`).
2. **\[Ingesta / AKS\]** Desplegar el **Dynatrace Azure Log Forwarder** en AKS con **Workload Identity (OIDC)** conectado al Event Hub y enviando logs hacia Dynatrace Grail.
3. **\[Métricas / Azure Monitor\]** Verificar que la integración de nube en Dynatrace cuente con permisos de *Monitoring Reader* sobre `Microsoft.DataFactory/factories`.
4. **\[Correlación End-to-End\]** Estandarizar en las plantillas de pipelines de ADF el envío de cabeceras de contexto (`x-adf-run-id`, `x-adf-pipeline-name`) hacia actividades que invoquen microservicios en AKS o Azure Functions.
5. **\[Validación\]** Ejecutar un pipeline de prueba (incluyendo una simulación de fallo controlado) y verificar en Dynatrace:
   * Métricas de ejecución y salud del *Integration Runtime* en la vista de infraestructura Azure.
   * Registros detallados de `PipelineRuns` y `ActivityRuns` en **Logs & Events** filtrando por `RunId`.
   * Continuidad de trazas hacia los microservicios backend en **Distributed Traces (PurePath)** y disparo de alertas en **Davis AI**.