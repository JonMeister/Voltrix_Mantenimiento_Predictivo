package workerpool

import (
	"fmt"
	"testing"
	"time"

	"github.com/JonMeister/Voltrix_Mantenimiento_Predictivo/internal/domain"
)

func buildSyntheticSnapshot(n int) SnapshotInsumos {
	activos := make([]domain.ActivoInsumo, n)
	alertas := make(map[string]domain.ResumenAlertasActivo, n/3+1)
	reportes := make(map[string]domain.HistoricoGeneracionActivo, n)
	pronosticos := make(map[string]domain.PronosticoPlantaInsumo, 20)

	tipos := []string{"panel_solar", "turbina_eolica", "banco_baterias"}
	estados := []string{"operativo", "operativo", "fuera_de_servicio", "operativo", "en_mantenimiento"}

	for p := 1; p <= 20; p++ {
		pid := fmt.Sprintf("PL-%03d", p)
		pronosticos[pid] = domain.PronosticoPlantaInsumo{
			PlantaID:              pid,
			DesviacionEsperadaPct: -float64((p*7)%35),
			PromedioProyectadoKwh: 35.0 + float64(p),
		}
	}

	for i := 0; i < n; i++ {
		pid := fmt.Sprintf("PL-%03d", (i%20)+1)
		aid := fmt.Sprintf("%s-ACT-%05d", pid, i+1)
		est := estados[i%len(estados)]
		activos[i] = domain.ActivoInsumo{
			ID:                 aid,
			PlantaID:           pid,
			TipoActivo:         tipos[i%len(tipos)],
			EstadoOperativo:    est,
			CapacidadNominalKw: 15.0 + float64(i%50),
		}
		if i%3 == 0 {
			alertas[aid] = domain.ResumenAlertasActivo{
				AlertasActivas:  (i % 5) + 1,
				AlertasCriticas: i % 3,
				UltimaCondicion: "caida_potencia",
			}
		}
		eff := 95.0 - float64((i*13)%45)
		reportes[aid] = domain.HistoricoGeneracionActivo{
			EficienciaPct: eff,
			SerieKwh:      []float64{eff + 6, eff + 3, eff, eff - 2, eff - 4},
		}
	}

	return SnapshotInsumos{
		Activos:     activos,
		Alertas:     alertas,
		Reportes:    reportes,
		Pronosticos: pronosticos,
	}
}

func TestEvaluarLotes_EquivalenciaSecuencialYParalelo(t *testing.T) {
	snap := buildSyntheticSnapshot(500)
	now := time.Date(2026, 11, 30, 12, 0, 0, 0, time.UTC)

	seq := EvaluarLotes(snap, EvalParams{
		Modo:         "secuencial",
		Workers:      1,
		UmbralRiesgo: 50,
		Now:          now,
	})
	if seq.Modo != "secuencial" || seq.Workers != 1 {
		t.Fatalf("esperado modo=secuencial workers=1, recibido modo=%s workers=%d", seq.Modo, seq.Workers)
	}
	if len(seq.Ordenes) == 0 {
		t.Fatalf("se esperaban órdenes generadas en el snapshot sintético")
	}

	// Verificamos equivalencia exacta para W=1 (pool), 2, 4, 8 y 16 (incluyendo tamaños no divisibles).
	// Nota: únicamente orden.ID usa UUID aleatorio por ejecución; todos los campos de negocio y el orden coinciden 1 a 1.
	for _, w := range []int{1, 2, 4, 8, 16} {
		par := EvaluarLotes(snap, EvalParams{
			Modo:         "paralelo",
			Workers:      w,
			TamanoLote:   16,
			UmbralRiesgo: 50,
			Now:          now,
		})
		if par.Modo != "paralelo" || par.Workers != w {
			t.Fatalf("W=%d: esperado modo=paralelo workers=%d, recibido modo=%s workers=%d", w, w, par.Modo, par.Workers)
		}
		if len(par.Ordenes) != len(seq.Ordenes) {
			t.Fatalf("W=%d: cantidad distinta de órdenes: seq=%d par=%d", w, len(seq.Ordenes), len(par.Ordenes))
		}
		for i := range seq.Ordenes {
			a, b := seq.Ordenes[i], par.Ordenes[i]
			if a.ActivoID != b.ActivoID ||
				a.PlantaID != b.PlantaID ||
				a.TipoActivo != b.TipoActivo ||
				a.TipoMantenimiento != b.TipoMantenimiento ||
				a.Prioridad != b.Prioridad ||
				a.Estado != b.Estado ||
				a.PuntajeRiesgo != b.PuntajeRiesgo ||
				a.CostoEstimado != b.CostoEstimado ||
				a.Motivo != b.Motivo ||
				a.FechaProgramada != b.FechaProgramada {
				t.Fatalf("W=%d índice %d difiere: seq=%+v vs par=%+v", w, i, a, b)
			}
		}
	}
}

func BenchmarkEvaluarLotes_1270_Secuencial(b *testing.B) {
	snap := buildSyntheticSnapshot(1270)
	now := time.Now().UTC()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		_ = EvaluarLotes(snap, EvalParams{Modo: "secuencial", Workers: 1, UmbralRiesgo: 50, Now: now})
	}
}

func BenchmarkEvaluarLotes_1270_Paralelo4(b *testing.B) {
	snap := buildSyntheticSnapshot(1270)
	now := time.Now().UTC()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		_ = EvaluarLotes(snap, EvalParams{Modo: "paralelo", Workers: 4, UmbralRiesgo: 50, Now: now})
	}
}
