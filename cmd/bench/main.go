package main

import (
	"flag"
	"fmt"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/JonMeister/Voltrix_Mantenimiento_Predictivo/internal/domain"
	"github.com/JonMeister/Voltrix_Mantenimiento_Predictivo/internal/workerpool"
)

func buildSnapshot(n int) workerpool.SnapshotInsumos {
	activos := make([]domain.ActivoInsumo, n)
	alertas := make(map[string]domain.ResumenAlertasActivo, n/3+1)
	reportes := make(map[string]domain.HistoricoGeneracionActivo, n)
	pronosticos := make(map[string]domain.PronosticoPlantaInsumo, 25)

	tipos := []string{"panel_solar", "turbina_eolica", "banco_baterias"}
	estados := []string{"operativo", "operativo", "fuera_de_servicio", "operativo", "en_mantenimiento"}

	for p := 1; p <= 25; p++ {
		pid := fmt.Sprintf("PL-%03d", p)
		pronosticos[pid] = domain.PronosticoPlantaInsumo{
			PlantaID:              pid,
			DesviacionEsperadaPct: -float64((p * 9) % 35),
			PromedioProyectadoKwh: 32.0 + float64(p),
		}
	}

	for i := 0; i < n; i++ {
		pid := fmt.Sprintf("PL-%03d", (i%25)+1)
		aid := fmt.Sprintf("%s-ACT-%05d", pid, i+1)
		activos[i] = domain.ActivoInsumo{
			ID:                 aid,
			PlantaID:           pid,
			TipoActivo:         tipos[i%len(tipos)],
			EstadoOperativo:    estados[i%len(estados)],
			CapacidadNominalKw: 15.0 + float64(i%60),
		}
		if i%3 == 0 {
			alertas[aid] = domain.ResumenAlertasActivo{
				AlertasActivas:  (i % 5) + 1,
				AlertasCriticas: i % 3,
				UltimaCondicion: "caida_potencia",
			}
		}
		eff := 95.0 - float64((i*13)%45)
		// Serie histórica diaria de 30 días (rango mensual real de Reportes)
		serie := make([]float64, 30)
		for d := 0; d < 30; d++ {
			serie[d] = eff + 10.0 - float64(d)*0.45
		}
		reportes[aid] = domain.HistoricoGeneracionActivo{
			EficienciaPct: eff,
			SerieKwh:      serie,
		}
	}

	return workerpool.SnapshotInsumos{
		Activos:     activos,
		Alertas:     alertas,
		Reportes:    reportes,
		Pronosticos: pronosticos,
	}
}

func parseInts(csv string) []int {
	parts := strings.Split(csv, ",")
	out := make([]int, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		v, err := strconv.Atoi(p)
		if err == nil && v > 0 {
			out = append(out, v)
		}
	}
	return out
}

func main() {
	sizesFlag := flag.String("sizes", "20000,100000,250000", "Tamaños de lote de activos separados por coma")
	workersFlag := flag.String("workers", "1,2,4,8", "Cantidades de workers separadas por coma (1 = línea base secuencial)")
	reps := flag.Int("reps", 5, "Repeticiones por configuración (se reporta mediana)")
	flag.Parse()

	sizes := parseInts(*sizesFlag)
	workerList := parseInts(*workersFlag)

	fmt.Printf("# Benchmark Local Preliminar — Voltrix Mantenimiento Predictivo (Equipo 6)\n")
	fmt.Printf("- CPU lógicas disponibles (`GOMAXPROCS`): %d\n", runtime.GOMAXPROCS(0))
	fmt.Printf("- Repeticiones por punto: %d (mediana en ms)\n\n", *reps)

	fmt.Println("| Activos (N) | Modo | Workers (p) | Mediana (ms) | Speedup S(p) | Eficiencia E(p) | Órdenes generadas |")
	fmt.Println("| :---: | :--- | :---: | :---: | :---: | :---: | :---: |")

	now := time.Now().UTC()
	for _, n := range sizes {
		snap := buildSnapshot(n)
		var baseNs float64

		for _, w := range workerList {
			modo := "paralelo"
			if w == 1 {
				modo = "secuencial"
			}
			// Warmup
			_ = workerpool.EvaluarLotes(snap, workerpool.EvalParams{
				Modo: modo, Workers: w, UmbralRiesgo: 50, Now: now,
			})

			samples := make([]int64, *reps)
			var ordenes int
			for r := 0; r < *reps; r++ {
				res := workerpool.EvaluarLotes(snap, workerpool.EvalParams{
					Modo: modo, Workers: w, UmbralRiesgo: 50, Now: now,
				})
				samples[r] = res.DuracionNs
				ordenes = len(res.Ordenes)
			}
			sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
			medNs := float64(samples[len(samples)/2])
			medMs := medNs / 1e6

			if w == 1 || baseNs == 0 {
				baseNs = medNs
			}
			speedup := baseNs / medNs
			eff := (speedup / float64(w)) * 100.0

			fmt.Printf("| %d | %s | %d | %.2f | %.2fx | %.1f%% | %d |\n",
				n, modo, w, medMs, speedup, eff, ordenes)
		}
	}
}
