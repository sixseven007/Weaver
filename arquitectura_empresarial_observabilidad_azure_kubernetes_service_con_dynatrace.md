# Arquitectura Empresarial: Observabilidad End-to-End de Azure Kubernetes Service (AKS) con Dynatrace

## 1. Resumen Ejecutivo

Esta arquitectura establece el estándar empresarial para implementar observabilidad integral (**métricas, logs y trazas distribuidas**) sobre clústeres de **Azure Kubernetes Service (AKS)** utilizando **Dynatrace** como plataforma central de monitoreo y análisis.

A diferencia de servicios *serverless* gestionados, AKS permite desplegar el **Dynatrace Operator** nativo sobre los nodos del clúster. Esto habilita una instrumentación profunda y automatizada (*Full-Stack* o *Cloud-Native Full-Stack*) mediante **OneAgent**, **ActiveGate** y **OpenTelemetry**, proporcionando visibilidad continua (*PurePath* / W3C Trace Context) desde la capa de red e infraestructura de Kubernetes hasta el código de cada microservicio, sus dependencias y los eventos del plano de control de Azure.

---

## 2. Diagrama de Arquitectura y Flujos de Telemetría

La solución se organiza en **tres capas sincronizadas** que convergen en Dynatrace a través de un ActiveGate desplegado dentro del propio clúster o VNet:

```text
                    [Ingress Controller / API Gateway (APIM)]
                                        │
                                        ▼
┌───────────────────────────────────────────────────────────────────────────────┐
│                        Azure Kubernetes Service (AKS)                         │
│                                                                               │
│  ┌─────────────────────────────────────────────────────────────────────────┐  │
│  │                       Nodo Worker (Linux / Windows)                     │  │
│  │                                                                         │  │
│  │  ┌───────────────────────────────┐   ┌───────────────────────────────┐  │  │
│  │  │  Pods de Aplicación           │   │  DaemonSet: OneAgent          │  │  │
│  │  │  (Inyección automática vía    │   │  - Métricas de Nodo/Contenedor│  │  │
│  │  │   Webhook del Operator)       │   │  - Recolección de Logs stdout │  │  │
│  │  └───────────────┬───────────────┘   └───────────────┬───────────────┘  │  │
│  └──────────────────┼───────────────────────────────────┼──────────────────┘  │
│                     │ (1) Trazas OTel / PurePath        │ (2) Métricas y Logs │
│                     ▼                                   ▼                     │
│  ┌─────────────────────────────────────┐  ┌────────────────────────────────┐  │
│  │  OpenTelemetry Collector (Opcional) │  │  Dynatrace ActiveGate (Pod)    │  │
│  │  - Filtrado PII / Tail Sampling     ├─▶│  - Enrutamiento privado a SaaS │  │
│  └─────────────────────────────────────┘  │  - Monitoreo API Kubernetes    │  │
│                                           └────────────────┬───────────────┘  │
└────────────────────────────────────────────────────────────┼──────────────────┘
                                                             │
         ┌───────────────────────────────────────────────────┼──────────────────┐
         │                                                   │                  │
         ▼ (3) Métricas y Control Plane Logs                 ▼ (Tráfico Cifrado)│
[Azure Monitor + Event Hubs] ──▶ [Log Forwarder] ──▶ [Dynatrace Platform (Grail)]
```

---

## 3. Componentes de la Arquitectura

| Pilar | Componente en AKS / Azure | Mecanismo de Recolección / Transporte | Destino en Dynatrace |
| :--- | :--- | :--- | :--- |
| **Orquestación de Observabilidad** | **Dynatrace Operator** (Helm Chart + CRD `DynaKube`) | Gestiona el ciclo de vida de OneAgent, ActiveGate y el *webhook* de inyección de código en los pods. | **Kubernetes Platform Monitoring** (Topología completa: Clúster, Nodos, Namespaces, Workloads, Pods). |
| **Métricas de Clúster y Contenedores** | **OneAgent (DaemonSet)** + **ActiveGate** + **Azure Monitor** | OneAgent recolecta métricas de CPU, memoria, red y disco; ActiveGate consulta la API de Kubernetes (`kube-state-metrics` nativo); Azure Monitor reporta el estado del recurso AKS. | **Infrastructure & Kubernetes Dashboards** (Límites vs. requests, throttling de CPU, OOMKilled, salud de node pools). |
| **Trazas Distribuidas** | **OneAgent CodeModules** (inyección automática) + **OpenTelemetry SDK / Collector** | Inyección automática de agentes en tiempo de ejecución (.NET, Java, Node.js, Python, Go) con propagación **W3C** (`traceparent`). | **Distributed Traces (PurePath)** + **Service Flow** (latencia por microservicio, consultas SQL, mensajería y llamadas externas). |
| **Logs de Pods y Control Plane** | **OneAgent Log Module** (`stdout`/`stderr`) + **AKS Diagnostic Settings** (`kube-apiserver`, `kube-audit`, `cluster-autoscaler`) | OneAgent lee logs directamente desde el runtime de contenedores (`containerd`) en el nodo; los logs del plano de control se envían vía **Event Hubs** + **Log Forwarder**. | **Dynatrace Log Management & Analytics** (Grail / DQL con enriquecimiento automático de metadatos de Kubernetes). |

---

## 4. Diseño Detallado por Pilar de Observabilidad

### 4.1. Despliegue del Dynatrace Operator (`cloudNativeFullStack`)

Para entornos empresariales en AKS, el modo recomendado en el recurso personalizado `DynaKube` es **`cloudNativeFullStack`**:

* **Cómo funciona:**
  1. Despliega **OneAgent** como un `DaemonSet` ligero en cada nodo para capturar métricas de infraestructura, red y logs de contenedores.
  2. Despliega un `Webhook` de admisión en Kubernetes que inyecta dinámicamente los módulos de instrumentación (*CodeModules*) mediante un `initContainer` al iniciar cada Pod, sin necesidad de modificar los `Dockerfile` ni el código fuente de las aplicaciones.
  3. Despliega **Dynatrace ActiveGate** como un `StatefulSet` interno que actúa como concentrador de tráfico hacia Dynatrace SaaS y recolecta métricas de la API de Kubernetes.

### 4.2. Métricas de Infraestructura, Kubernetes y Aplicaciones

1. **Nivel Nodo y Contenedor:** OneAgent captura métricas granulares de Linux/Windows, uso de IOPS, tráfico de red por pod y métricas de runtime (JVM, CLR, V8).
2. **Nivel Orquestador (K8s API):** ActiveGate consulta el servidor de API de AKS para obtener estados de *Deployments*, *StatefulSets*, *HPA/KEDA*, eventos de programación (*Scheduling*) y cuotas de recursos.
3. **Nivel Recurso Azure (`Microsoft.ContainerService/managedClusters`):** La integración nativa de Azure Monitor complementa la visión reportando el estado de los *Node Pools* y métricas de red de Azure CNI.

### 4.3. Trazas Distribuidas (PurePath + OpenTelemetry)

* **Instrumentación Automática:** Al desplegar un pod en un *Namespace* etiquetado para monitoreo, el *webhook* del Operator inyecta la librería de Dynatrace, generando trazas distribuidas de extremo a extremo (*PurePath*) de forma inmediata.
* **Integración con OpenTelemetry:** Para servicios instrumentados con estándares OpenTelemetry o que requieran procesamiento avanzado (como redacción de PII o *tail-based sampling*), se despliega un **OpenTelemetry Collector** en AKS que recibe trazas OTLP y las reenvía hacia el **Dynatrace ActiveGate** local (`https://dynatrace-activegate.dynatrace.svc:443/e/<env-id>/api/v2/otlp/v1/traces`).
* **Correlación con APIM / Functions / Container Apps:** Gracias al estándar **W3C Trace Context**, las trazas iniciadas en Azure API Management continúan sin interrupción a través de los microservicios en AKS y sus llamadas hacia bases de datos o colas de mensajería.

### 4.4. Logs de Contenedores y Control Plane de AKS

1. **Logs de Aplicaciones (`stdout`/`stderr`):**
   * El módulo de logs de **OneAgent** recolecta los archivos de registro directamente desde `/var/log/containers/` en cada nodo.
   * **Enriquecimiento automático:** Cada línea de log es etiquetada automáticamente con `k8s.cluster.name`, `k8s.namespace.name`, `k8s.pod.name`, `k8s.container.name`, y vinculada con `dt.trace_id` y `dt.span_id`.
   * **Gobernanza:** Se definen reglas de ingesta (*Log Ingest Rules*) para descartar logs de depuración o rutas ruidosas antes de su almacenamiento en Grail.
2. **Logs del Plano de Control de AKS (Seguridad y Auditoría):**
   * Dado que Microsoft gestiona los nodos maestros en AKS, los logs de `kube-apiserver`, `kube-audit-admin`, `kube-scheduler` y `guard` se exportan mediante **Diagnostic Settings** hacia **Azure Event Hubs** y se ingieren en Dynatrace a través del **Dynatrace Azure Log Forwarder** (autenticado con **Workload Identity / OIDC**).

---

## 5. Seguridad, Redes y Optimización de Costos (DDUs)

* **Gestión de Secretos sin Credenciales Estáticas:**
  * Los tokens del Operator (`apiToken` y `dataIngestToken`) se almacenan exclusivamente en **Azure Key Vault** y se sincronizan hacia el secreto `dynakube` en el namespace `dynatrace` mediante el **Secrets Store CSI Driver** autenticado con **Microsoft Entra Workload Identity (OIDC)**.
* **Aislamiento de Red (Clústeres Privados):**
  * Todo el tráfico de telemetría de los pods y nodos hacia el exterior se concentra en el **Dynatrace ActiveGate** interno, permitiendo abrir una única regla de salida HTTPS (`443`) en **Azure Firewall** hacia los endpoints de Dynatrace SaaS (o utilizando **Azure Private Link** si el entorno Dynatrace lo soporta).
* **Control de Alcance y Costos (DDUs):**
  * Configurar `namespaceSelector` en el manifiesto `DynaKube` para excluir namespaces de sistema (`kube-system`, `gatekeeper-system`, `calico-system`) de la inyección de código de aplicación, manteniendo únicamente el monitoreo de infraestructura.
  * Excluir endpoints de sondas de Kubernetes (`/healthz`, `/livez`, `/readyz`, `/metrics`) mediante reglas de detección de transacciones para evitar consumo innecesario de DDUs por tráfico sintético.

---

## 6. Checklist de Implementación

1. **\[Seguridad / Key Vault\]** Crear los tokens en Dynatrace con permisos mínimos (`Operator`, `DataIngest`, `ActiveGate`) y almacenarlos en **Azure Key Vault**.
2. **\[AKS / Secretos\]** Configurar **Workload Identity (OIDC)** y el **Secrets Store CSI Driver** en AKS para proyectar los tokens hacia el namespace `dynatrace`.
3. **\[Despliegue Operator\]** Instalar el **Dynatrace Operator** vía Helm y aplicar el manifiesto `DynaKube` en modo `cloudNativeFullStack` habilitando `ActiveGate` y `LogMonitoring`.
4. **\[Control Plane Logs\]** Configurar **Diagnostic Settings** en el recurso AKS (`kube-audit-admin`, `cluster-autoscaler`) apuntando a **Azure Event Hubs** + **Dynatrace Log Forwarder**.
5. **\[Validación\]** Verificar en la consola de Dynatrace:
   * Visualización del clúster completo en **Kubernetes** (nodos, namespaces, pods y métricas de recursos).
   * Inyección exitosa de *CodeModules* en los pods de negocio y generación de **Distributed Traces (PurePath)**.
   * Consulta de logs de contenedores y eventos de auditoría en **Logs & Events** correlacionados con `trace_id`.