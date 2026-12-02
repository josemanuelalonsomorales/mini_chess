# Mini Chess en Kubernetes

Mini Chess es un juego de ajedrez de 5 × 5 con 20 piezas. Permite registrar usuarios, iniciar sesión, consultar el tablero, mover piezas y reiniciar la partida. El frontend muestra el nombre del Pod que respondió a cada consulta mediante el encabezado `X-Instance-Id`.

## Ver la demostración en Windows

En la computadora que ya tiene el proyecto desplegado, abre Docker Desktop, espera a que Kubernetes esté en ejecución y abre Windows PowerShell en la raíz del repositorio.

```powershell
kubectl --context docker-desktop -n mini-chess get deployments
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File ".\k8s\scripts\presentar.ps1"
```

Mantén abierta la consola mientras utilizas estos accesos locales.

| Servicio | Dirección | Qué mostrar |
| --- | --- | --- |
| Mini Chess | [Abrir juego](http://127.0.0.1:18800/) | Registra un usuario, inicia sesión y mueve el peón blanco de A2 a A3 en el tablero inicial. Observa **Instancia Activa**. |
| Jaeger | [Buscar trazas](http://127.0.0.1:18686/) | Selecciona `api-gateway` y `POST /api/mover`. Abre la traza para seguir la llamada gRPC y los tramos de envío y procesamiento de Kafka. |
| Grafana | [Abrir Grafana](http://127.0.0.1:18300/) | En **Explore**, selecciona Loki para filtrar logs por Pod o Prometheus para consultar las métricas de Istio. |

Grafana utiliza la cuenta local provisionada durante el despliegue. Un administrador con acceso al clúster puede consultar el Secret `grafana` en el namespace `observability`. Al terminar, **Ctrl+C** cierra los túneles y deja los servicios en Kubernetes. El parámetro `-Comprobar` permite verificar los tres accesos y cerrarlos automáticamente.

## Arquitectura

```mermaid
flowchart LR
    Web[Navegador] -->|HTTP| N[Nginx]
    N -->|HTTP| A[API Gateway]
    A -->|gRPC| G[Game Service × 3]
    A -->|gRPC| U[Users Service × 3]
    G --> P[(PostgreSQL)]
    U --> P
    G -->|games.events| K[(Kafka)]
    U -->|users.events| K
    K --> E[Events Consumer × 3]
```

**Game Service** aplica las reglas de movimiento y lee la partida y sus piezas dentro de una transacción. PostgreSQL conserva el estado compartido entre las réplicas. **Users Service** gestiona registro y autenticación. **Events Consumer** procesa los eventos de registro, movimiento y reinicio y confirma el offset después de procesar el mensaje.

## Despliegue y código

| Ubicación | Contenido |
| --- | --- |
| [api-gateway](api-gateway), [nginx-gateway](nginx-gateway) | API HTTP, cliente gRPC, frontend y proxy de entrada |
| [services](services), [proto](proto) | Microservicios Go, contratos Protobuf e instrumentación OpenTelemetry |
| [db](db), [k8s/base](k8s/base) | Esquema, datos iniciales, PostgreSQL, Kafka y volúmenes persistentes |
| [k8s/build](k8s/build), [k8s/app](k8s/app) | Registro de imágenes, Deployments y Services |
| [k8s/security](k8s/security) | mTLS estricto, balanceo y política de reintentos para escrituras |
| [k8s/observability](k8s/observability) | Configuración de Alloy, Loki, Prometheus, Grafana y Jaeger |
| [k8s/scripts](k8s/scripts) | Construcción, despliegue de datos, acceso local y verificaciones |

El entorno de demostración usa Kubernetes de Docker Desktop con un nodo, WSL 2 con un límite de 10 GB y almacenamiento local. Para preparar una instalación nueva, configura Istio con inyección de sidecar, ejecuta `deploy-data.ps1` y luego `build-images.ps1` desde [k8s/scripts](k8s/scripts). Con las imágenes disponibles, aplica `kubectl --context docker-desktop apply -k k8s/app` y `kubectl --context docker-desktop apply -f k8s/security`. La observabilidad requiere sus releases Helm, los valores y permisos correspondientes y el manifiesto de Jaeger. El lanzador de presentación presupone que estos componentes están desplegados. El [archivo de Docker Compose](docker-compose.yml) corresponde al entorno alternativo original.

## Pruebas y resultados

Los verificadores de integración usan PowerShell 7.4 o posterior. El lanzador de presentación también funciona en Windows PowerShell 5.1. Las pruebas funcionales crean usuarios de demostración y restablecen el tablero.

| Prueba | Evidencia del entorno local |
| --- | --- |
| Funcional y balanceo | Registro, acceso, rechazo de movimiento inválido, A2–A3 y reinicio. En una muestra posterior a la recuperación, cada réplica atendió 10 de 30 consultas. |
| mTLS | El heartbeat y gRPC funcionaron desde un cliente con sidecar. El destino rechazó ambas conexiones en texto claro. |
| Logs y métricas | Grafana consultó los logs de nueve Pods de microservicios. Prometheus recolectó métricas de esos nueve Pods y de ambos gateways cada 15 segundos. |
| Trazas | Jaeger mostró una jugada desde el API Gateway hasta Game Service y el consumidor Kafka bajo el mismo identificador de traza. |
| Recuperación | Al eliminar un Pod de Game Service, las 67 lecturas del ensayo devolvieron el mismo tablero. El reemplazo apareció listo a los 8,5 segundos. |

La prueba de recuperación cubre la pérdida de un Pod en un nodo disponible. Las colas de publicación Kafka están en memoria y una caída entre el commit de PostgreSQL y la publicación puede perder un evento. Jaeger conserva las trazas en memoria durante la vida de su Pod.
