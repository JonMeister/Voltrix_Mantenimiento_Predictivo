package workerpool

import (
	"fmt"
	"math"
	"strings"
	"sync"
	"time"

	"github.com/JonMeister/Voltrix_Mantenimiento_Predictivo/internal/domain"
	"github.com/google/uuid"
)

// SnapshotInsumos agrupa los datos de entrada de solo lectura (inmutables) para
// que los workers concurrentes evalúen sublotes sin locks ni condiciones de carrera.
type SnapshotInsumos struct {
	Activos     []domain.ActivoInsumo
	Alertas     map[string]domain.ResumenAlertasActivo
	Reportes    map[string]domain.HistoricoGeneracionActivo
	Pronosticos map[string]domain.PronosticoPlantaInsumo
}

type EvalParams struct {
	Modo         string // "secuencial" | "paralelo"
	Workers      int
	TamanoLote   int
	UmbralRiesgo float64
	Now          time.Time
}

type EvalResult struct {
	Ordenes      []domain.OrdenMantenimiento
	DuracionMs   int64
	DuracionNs   int64
	ComputeMaxNs int64 // Tiempo de cómputo puro del worker más lento (ruta crítica de cómputo)
	ComputeAvgNs int64 // Tiempo promedio de cómputo puro por worker
	MergeNs      int64 // Tiempo secuencial de consolidación final (ordered -> merged)
	OverheadNs   int64 // DuracionNs - ComputeMaxNs - MergeNs (canales, goroutines, despacho y sincronización)
	NumLotes     int
	TamanoLote   int
	Workers      int
	Modo         string
}

type batchJob struct {
	idx     int
	activos []domain.ActivoInsumo
}

type batchResult struct {
	idx     int
	ordenes []domain.OrdenMantenimiento
}

// EvaluarLotes ejecuta la evaluación predictiva de activos en dos modos comparables:
//   - "secuencial": línea base en 1 goroutine (W=1).
//   - "paralelo": descomposición por lotes con Worker Pool en Go (canales jobs/results + sync.WaitGroup).
//
// Ambos modos son determinísticos y producen exactamente los mismos puntajes, prioridades y costos
// en el mismo orden de activos.
func EvaluarLotes(snap SnapshotInsumos, params EvalParams) EvalResult {
	start := time.Now()
	if len(snap.Activos) == 0 {
		modo := params.Modo
		if modo != "secuencial" {
			modo = "paralelo"
		}
		return EvalResult{
			Ordenes:    []domain.OrdenMantenimiento{},
			DuracionMs: 0,
			DuracionNs: 0,
			Workers:    1,
			Modo:       modo,
		}
	}

	// Línea base secuencial pura (sin canales, goroutines ni consolidación)
	if params.Modo == "secuencial" || (params.Modo != "paralelo" && params.Workers <= 1) {
		ordenes := evaluarSublote(snap, snap.Activos, params.UmbralRiesgo, params.Now)
		elapsed := time.Since(start)
		ns := elapsed.Nanoseconds()
		return EvalResult{
			Ordenes:      ordenes,
			DuracionMs:   elapsed.Milliseconds(),
			DuracionNs:   ns,
			ComputeMaxNs: ns,
			ComputeAvgNs: ns,
			MergeNs:      0,
			OverheadNs:   0,
			NumLotes:     1,
			TamanoLote:   len(snap.Activos),
			Workers:      1,
			Modo:         "secuencial",
		}
	}

	// Versión paralela: descomposición de datos por lotes + Worker Pool
	workers := params.Workers
	if workers < 1 {
		workers = 1
	}
	if workers > 64 {
		workers = 64
	}

	batchSize := params.TamanoLote
	if batchSize <= 0 {
		// 4 sublotes por worker para balanceo dinámico de carga (acotado entre 1 y 64)
		batchSize = (len(snap.Activos) + (workers*4 - 1)) / (workers * 4)
		if batchSize < 1 {
			batchSize = 1
		}
		if batchSize > 64 {
			batchSize = 64
		}
	}

	numBatches := (len(snap.Activos) + batchSize - 1) / batchSize
	if workers > numBatches {
		workers = numBatches
	}

	jobs := make(chan batchJob, numBatches)
	results := make(chan batchResult, numBatches)
	workerComputeNs := make([]int64, workers)

	var wg sync.WaitGroup
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		workerID := w
		go func() {
			defer wg.Done()
			var localComputeNs int64
			for job := range jobs {
				t0 := time.Now()
				parciales := evaluarSublote(snap, job.activos, params.UmbralRiesgo, params.Now)
				localComputeNs += time.Since(t0).Nanoseconds()
				results <- batchResult{idx: job.idx, ordenes: parciales}
			}
			workerComputeNs[workerID] = localComputeNs
		}()
	}

	for b := 0; b < numBatches; b++ {
		lo := b * batchSize
		hi := lo + batchSize
		if hi > len(snap.Activos) {
			hi = len(snap.Activos)
		}
		jobs <- batchJob{idx: b, activos: snap.Activos[lo:hi]}
	}
	close(jobs)

	go func() {
		wg.Wait()
		close(results)
	}()

	// Consolidación determinística preservando el orden original de lotes
	ordered := make([][]domain.OrdenMantenimiento, numBatches)
	totalOrders := 0
	for res := range results {
		ordered[res.idx] = res.ordenes
		totalOrders += len(res.ordenes)
	}

	mergeStart := time.Now()
	merged := make([]domain.OrdenMantenimiento, 0, totalOrders)
	for _, chunk := range ordered {
		merged = append(merged, chunk...)
	}
	end := time.Now()

	elapsed := end.Sub(start)
	elapsedNs := elapsed.Nanoseconds()
	mergeNs := end.Sub(mergeStart).Nanoseconds()

	var computeMaxNs, computeSumNs int64
	for _, cns := range workerComputeNs {
		computeSumNs += cns
		if cns > computeMaxNs {
			computeMaxNs = cns
		}
	}
	computeAvgNs := computeSumNs / int64(workers)
	overheadNs := elapsedNs - computeMaxNs - mergeNs
	if overheadNs < 0 {
		overheadNs = 0
	}

	return EvalResult{
		Ordenes:      merged,
		DuracionMs:   elapsed.Milliseconds(),
		DuracionNs:   elapsedNs,
		ComputeMaxNs: computeMaxNs,
		ComputeAvgNs: computeAvgNs,
		MergeNs:      mergeNs,
		OverheadNs:   overheadNs,
		NumLotes:     numBatches,
		TamanoLote:   batchSize,
		Workers:      workers,
		Modo:         "paralelo",
	}
}

func evaluarSublote(snap SnapshotInsumos, activos []domain.ActivoInsumo, umbral float64, now time.Time) []domain.OrdenMantenimiento {
	out := make([]domain.OrdenMantenimiento, 0)
	bogotaLoc := time.FixedZone("COT", -5*3600)

	for _, activo := range activos {
		if activo.EstadoOperativo == "en_mantenimiento" {
			continue
		}

		sEstado := scoreEstado(activo.EstadoOperativo)

		alerta := snap.Alertas[activo.ID]
		if alerta.AlertasActivas == 0 {
			alerta = snap.Alertas[activo.PlantaID]
		}
		sAlertas := math.Min(100, float64(alerta.AlertasActivas*20+alerta.AlertasCriticas*50))

		rep, hasRep := snap.Reportes[activo.ID]
		if !hasRep {
			rep, hasRep = snap.Reportes[activo.PlantaID]
		}
		eficienciaPct := 90.0
		pendientePenal := 0.0
		var avgHistKwh float64
		if hasRep {
			eficienciaPct = rep.EficienciaPct
			slope := linearSlope(rep.SerieKwh)
			if slope < 0 {
				pendientePenal = math.Min(30, math.Abs(slope)*3.0)
			}
			avgHistKwh = meanSlice(rep.SerieKwh)
		}
		sEficiencia := clamp((100.0-eficienciaPct)*1.5+pendientePenal, 0, 100)

		pron := snap.Pronosticos[activo.PlantaID]
		devPron := pron.DesviacionEsperadaPct
		// Si contamos con histórico diario (Equipo 4) y promedio proyectado (Equipo 5),
		// medimos también la caída proyectada respecto al promedio histórico real.
		if avgHistKwh > 0 && pron.PromedioProyectadoKwh > 0 {
			devVsHist := clamp(((pron.PromedioProyectadoKwh-avgHistKwh)/avgHistKwh)*100.0, -100, 100)
			if devVsHist < devPron {
				devPron = devVsHist
			}
		}
		sPronostico := 0.0
		if devPron < 0 {
			sPronostico = math.Min(100, math.Abs(devPron)*2.0)
		}

		// Pesos predictivos: Alertas 35%, Eficiencia 25%, Estado 25%, Pronóstico 15%
		puntaje := math.Min(100, 0.25*sEstado+0.35*sAlertas+0.25*sEficiencia+0.15*sPronostico)

		// Reglas de seguridad operativa: fuera_de_servicio -> mínimo crítico (85); alerta crítica -> mínimo ordenable (50)
		if strings.ToLower(activo.EstadoOperativo) == "fuera_de_servicio" {
			if puntaje < 85.0 {
				puntaje = 85.0
			}
		} else if alerta.AlertasCriticas > 0 && puntaje < 50.0 {
			puntaje = 50.0
		}

		puntaje = math.Round(puntaje*100) / 100

		if puntaje < umbral {
			continue
		}

		prioridad, tipoMant, factor, diasPlazo := clasificar(puntaje)
		costo := math.Round(costoBaseCOP(activo.TipoActivo) * factor)
		motivo := construirMotivo(activo.EstadoOperativo, alerta, eficienciaPct, devPron)

		shortUUID := strings.ToUpper(strings.ReplaceAll(uuid.New().String(), "-", "")[:8])
		ordenID := fmt.Sprintf("OM-%s-%s", now.UTC().Format("20060102"), shortUUID)

		out = append(out, domain.OrdenMantenimiento{
			ID:                ordenID,
			PlantaID:          activo.PlantaID,
			ActivoID:          activo.ID,
			TipoActivo:        activo.TipoActivo,
			TipoMantenimiento: tipoMant,
			Prioridad:         prioridad,
			Estado:            "programada",
			PuntajeRiesgo:     puntaje,
			Motivo:            motivo,
			CostoEstimado:     costo,
			Moneda:            "COP",
			FechaProgramada:   now.In(bogotaLoc).AddDate(0, 0, diasPlazo).Format(time.RFC3339),
			GeneradoEn:        now.UTC().Format(time.RFC3339),
			FactoresEvaluados: &domain.FactoresEvaluados{
				EstadoActivo:            activo.EstadoOperativo,
				AlertasActivas:          alerta.AlertasActivas,
				AlertasCriticas:         alerta.AlertasCriticas,
				EficienciaHistoricaPct:  math.Round(eficienciaPct*10) / 10,
				DesviacionPronosticoPct: math.Round(devPron*10) / 10,
			},
		})
	}
	return out
}

func scoreEstado(estado string) float64 {
	if strings.ToLower(estado) == "fuera_de_servicio" {
		return 100
	}
	return 10
}

func clasificar(puntaje float64) (prioridad, tipo string, factor float64, diasPlazo int) {
	switch {
	case puntaje >= 85:
		return "critica", "correctivo", 1.60, 1
	case puntaje >= 75:
		return "alta", "predictivo", 1.25, 3
	case puntaje >= 65:
		return "media", "predictivo", 1.15, 5
	default:
		return "baja", "preventivo", 1.00, 10
	}
}

func costoBaseCOP(tipoActivo string) float64 {
	switch tipoActivo {
	case "turbina_eolica":
		return 650000
	case "banco_baterias":
		return 530000
	default:
		return 360000
	}
}

func linearSlope(series []float64) float64 {
	n := float64(len(series))
	if n < 2 {
		return 0
	}
	var sumX, sumY, sumXY, sumX2 float64
	for i, y := range series {
		x := float64(i)
		sumX += x
		sumY += y
		sumXY += x * y
		sumX2 += x * x
	}
	denom := n*sumX2 - sumX*sumX
	if denom == 0 {
		return 0
	}
	return (n*sumXY - sumX*sumY) / denom
}

func construirMotivo(estado string, alerta domain.ResumenAlertasActivo, eficienciaPct, devPron float64) string {
	var parts []string
	if estado == "fuera_de_servicio" {
		parts = append(parts, "activo en estado fuera_de_servicio")
	}
	if alerta.AlertasCriticas > 0 {
		parts = append(parts, fmt.Sprintf("%d alertas críticas activas", alerta.AlertasCriticas))
	} else if alerta.AlertasActivas > 0 {
		parts = append(parts, fmt.Sprintf("%d alertas activas", alerta.AlertasActivas))
	}
	if eficienciaPct < 85 {
		parts = append(parts, fmt.Sprintf("caída de eficiencia histórica (%.1f%%)", eficienciaPct))
	}
	if devPron < -10 {
		parts = append(parts, fmt.Sprintf("desviación proyectada de %.1f%%", devPron))
	}
	if len(parts) == 0 {
		return "Umbral de riesgo superado en evaluación predictiva programada."
	}
	msg := strings.Join(parts, ", ")
	return strings.ToUpper(msg[:1]) + msg[1:] + "."
}

func clamp(v, minV, maxV float64) float64 {
	if v < minV {
		return minV
	}
	if v > maxV {
		return maxV
	}
	return v
}

func meanSlice(vals []float64) float64 {
	if len(vals) == 0 {
		return 0
	}
	var sum float64
	for _, v := range vals {
		sum += v
	}
	return sum / float64(len(vals))
}
