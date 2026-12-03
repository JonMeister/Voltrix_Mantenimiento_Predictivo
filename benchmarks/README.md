# Benchmark Local — Voltrix Mantenimiento Predictivo (Equipo 6, v1.2.0)

## Hardware y Entorno de Medición

- **CPU:** `AMD Ryzen 7 4800H with Radeon Graphics`
- **Núcleos / Hilos:** `8` núcleos físicos / `16` CPU lógicas (`GOMAXPROCS = 16`)
- **RAM total:** `22.3 GiB`
- **Sistema Operativo:** `linux/amd64` (kernel `7.0.0-44-generic`)
- **Compilador / Runtime:** `go1.22.12`
- **Fecha (UTC):** `2026-12-03T02:20:19Z`

## Metodología y Alcance del Cronómetro

- **Qué incluye el cronómetro (`EvaluarLotes`):** tiempo total de pared (*wall-clock* en nanosegundos) desde el inicio de la evaluación hasta entregar el slice consolidado final. En `paralelo` incluye: cálculo de tamaño de lote, creación de canales `jobs`/`results`, creación de goroutines, despacho de sublotes, cómputo paralelo (`evaluarSublote`), sincronización (`sync.WaitGroup`), recolección por índice y concatenación ordenada final (`merge`).
- **Qué queda fuera del cronómetro:** la construcción previa de `SnapshotInsumos` (entrada en RAM). En la API HTTP, las llamadas de red a Equipos 1/3/4/5 (Fase 1) y el `BatchInsert` a PostgreSQL (Fase 3) tampoco forman parte de esta métrica.
- **Línea base (`secuencial`, `W=1`):** ejecuta directamente `evaluarSublote` sin canales, goroutines ni `merge`. Además se ejecuta `paralelo (W=1)` para medir de forma directa el costo base del Worker Pool.
- **Datos determinísticos y control de GC/frecuencia:** `buildSnapshot(N)` es determinístico (sin semillas aleatorias variables entre corridas). Antes de iniciar las mediciones se ejecuta un precalentamiento global de CPU para estabilizar la frecuencia del procesador, y antes de cada configuración se realiza 1 *warmup* más `runtime.GC()` previo a cada una de las `7` repeticiones.
- **Equivalencia verificada:** en todos los puntos `(N, W)` se valida campo a campo (`activoId`, `plantaId`, `tipoActivo`, `tipoMantenimiento`, `prioridad`, `estado`, `puntajeRiesgo`, `costoEstimado`, `motivo`, `fechaProgramada`) y orden exacto contra `secuencial` (únicamente `orden.ID` usa UUID aleatorio por ejecución).

## Tabla 1 — Rendimiento, Speedup y Eficiencia

| Activos (N) | Modo | Workers (p) | Mediana (ms) | Desv. Est. (ms) | Speedup S(p) | Eficiencia E(p) | Órdenes | Equivalencia |
| :---: | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| 1270 | secuencial | 1 | 2.121 | 0.929 | 1.00x | 100.0% | 316 | OK |
| 1270 | paralelo | 1 | 3.059 | 0.841 | 0.69x | 69.3% | 316 | OK |
| 1270 | paralelo | 2 | 1.961 | 0.160 | 1.08x | 54.1% | 316 | OK |
| 1270 | paralelo | 4 | 1.207 | 0.115 | 1.76x | 43.9% | 316 | OK |
| 1270 | paralelo | 8 | 0.853 | 0.118 | 2.49x | 31.1% | 316 | OK |
| 1270 | paralelo | 12 | 0.664 | 0.111 | 3.19x | 26.6% | 316 | OK |
| 1270 | paralelo | 16 | 0.819 | 0.177 | 2.59x | 16.2% | 316 | OK |
| 20000 | secuencial | 1 | 29.923 | 14.016 | 1.00x | 100.0% | 4978 | OK |
| 20000 | paralelo | 1 | 44.356 | 10.156 | 0.67x | 67.5% | 4978 | OK |
| 20000 | paralelo | 2 | 23.181 | 6.481 | 1.29x | 64.5% | 4978 | OK |
| 20000 | paralelo | 4 | 10.774 | 1.561 | 2.78x | 69.4% | 4978 | OK |
| 20000 | paralelo | 8 | 6.273 | 0.392 | 4.77x | 59.6% | 4978 | OK |
| 20000 | paralelo | 12 | 4.338 | 0.900 | 6.90x | 57.5% | 4978 | OK |
| 20000 | paralelo | 16 | 3.712 | 0.420 | 8.06x | 50.4% | 4978 | OK |
| 100000 | secuencial | 1 | 129.642 | 12.222 | 1.00x | 100.0% | 24889 | OK |
| 100000 | paralelo | 1 | 125.710 | 12.236 | 1.03x | 103.1% | 24889 | OK |
| 100000 | paralelo | 2 | 69.941 | 7.098 | 1.85x | 92.7% | 24889 | OK |
| 100000 | paralelo | 4 | 35.861 | 2.713 | 3.62x | 90.4% | 24889 | OK |
| 100000 | paralelo | 8 | 21.870 | 3.598 | 5.93x | 74.1% | 24889 | OK |
| 100000 | paralelo | 12 | 16.217 | 0.750 | 7.99x | 66.6% | 24889 | OK |
| 100000 | paralelo | 16 | 14.317 | 0.916 | 9.05x | 56.6% | 24889 | OK |
| 250000 | secuencial | 1 | 295.543 | 15.251 | 1.00x | 100.0% | 62222 | OK |
| 250000 | paralelo | 1 | 325.769 | 17.840 | 0.91x | 90.7% | 62222 | OK |
| 250000 | paralelo | 2 | 168.110 | 11.390 | 1.76x | 87.9% | 62222 | OK |
| 250000 | paralelo | 4 | 86.532 | 3.793 | 3.42x | 85.4% | 62222 | OK |
| 250000 | paralelo | 8 | 50.342 | 2.586 | 5.87x | 73.4% | 62222 | OK |
| 250000 | paralelo | 12 | 40.657 | 1.812 | 7.27x | 60.6% | 62222 | OK |
| 250000 | paralelo | 16 | 33.614 | 1.358 | 8.79x | 55.0% | 62222 | OK |

## Tabla 2 — Desglose Medido del Tiempo (Cómputo vs. Merge vs. Overhead del Pool)

Corresponde a la repetición mediana (descomposición aditiva exacta sin solapamiento: `Total = Cómputo máx worker + Merge secuencial + Overhead pool/canales`).

| Activos (N) | Modo | Workers (p) | Lotes | Total (ms) | Cómputo máx worker (ms) | Merge secuencial (ms) | Overhead pool/canales (ms) | % (Merge + Overhead) |
| :---: | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| 1270 | secuencial | 1 | 1 | 2.121 | 2.121 | 0.000 | 0.000 | 0.0% |
| 1270 | paralelo | 1 | 20 | 3.059 | 2.836 | 0.019 | 0.204 | 7.3% |
| 1270 | paralelo | 2 | 20 | 1.961 | 1.792 | 0.057 | 0.113 | 8.6% |
| 1270 | paralelo | 4 | 20 | 1.207 | 1.045 | 0.056 | 0.106 | 13.4% |
| 1270 | paralelo | 8 | 32 | 0.853 | 0.629 | 0.092 | 0.132 | 26.2% |
| 1270 | paralelo | 12 | 48 | 0.664 | 0.413 | 0.067 | 0.185 | 37.8% |
| 1270 | paralelo | 16 | 64 | 0.819 | 0.522 | 0.078 | 0.220 | 36.3% |
| 20000 | secuencial | 1 | 1 | 29.923 | 29.923 | 0.000 | 0.000 | 0.0% |
| 20000 | paralelo | 1 | 313 | 44.356 | 41.645 | 0.176 | 2.535 | 6.1% |
| 20000 | paralelo | 2 | 313 | 23.181 | 21.939 | 0.246 | 0.996 | 5.4% |
| 20000 | paralelo | 4 | 313 | 10.774 | 10.111 | 0.196 | 0.468 | 6.2% |
| 20000 | paralelo | 8 | 313 | 6.273 | 5.841 | 0.222 | 0.210 | 6.9% |
| 20000 | paralelo | 12 | 313 | 4.338 | 3.854 | 0.231 | 0.253 | 11.2% |
| 20000 | paralelo | 16 | 313 | 3.712 | 3.367 | 0.242 | 0.102 | 9.3% |
| 100000 | secuencial | 1 | 1 | 129.642 | 129.642 | 0.000 | 0.000 | 0.0% |
| 100000 | paralelo | 1 | 1563 | 125.710 | 116.844 | 1.308 | 7.558 | 7.1% |
| 100000 | paralelo | 2 | 1563 | 69.941 | 65.709 | 1.260 | 2.973 | 6.1% |
| 100000 | paralelo | 4 | 1563 | 35.861 | 33.153 | 1.326 | 1.382 | 7.6% |
| 100000 | paralelo | 8 | 1563 | 21.870 | 19.890 | 1.389 | 0.591 | 9.1% |
| 100000 | paralelo | 12 | 1563 | 16.217 | 13.988 | 1.605 | 0.625 | 13.7% |
| 100000 | paralelo | 16 | 1563 | 14.317 | 12.427 | 1.416 | 0.474 | 13.2% |
| 250000 | secuencial | 1 | 1 | 295.543 | 295.543 | 0.000 | 0.000 | 0.0% |
| 250000 | paralelo | 1 | 3907 | 325.769 | 302.253 | 3.483 | 20.034 | 7.2% |
| 250000 | paralelo | 2 | 3907 | 168.110 | 157.025 | 3.237 | 7.848 | 6.6% |
| 250000 | paralelo | 4 | 3907 | 86.532 | 79.417 | 3.652 | 3.463 | 8.2% |
| 250000 | paralelo | 8 | 3907 | 50.342 | 45.575 | 3.308 | 1.459 | 9.5% |
| 250000 | paralelo | 12 | 3907 | 40.657 | 35.501 | 4.010 | 1.145 | 12.7% |
| 250000 | paralelo | 16 | 3907 | 33.614 | 29.296 | 3.327 | 0.990 | 12.8% |
