#!/usr/bin/env bash
# Rodada completa de teste de carga:
#   sobe app e banco atualizados, repopula o banco, roda o k6
#   e junta tudo em resultados/<data-hora>/
cd "$(dirname "$0")"

RODADA="resultados/$(date +%Y%m%d-%H%M%S)"
CONTAINER=k6-teste-carga
mkdir -p "$RODADA"

psql_db() {
  docker compose exec -T db psql -U postgres -d postgres_db -X -v ON_ERROR_STOP=1 "$@"
}

cpu_stat() {  # $1 = serviço
  docker compose exec -T "$1" cat /sys/fs/cgroup/cpu.stat
}

# Diretório do cgroup de um container no host (Docker rootless ou rootful, cgroup v2)
cgroup_dir() {  # $1 = id ou nome do container
  local id
  id=$(docker inspect -f '{{.Id}}' "$1" 2>/dev/null) || return 1
  find /sys/fs/cgroup -type d -name "*$id*" -print -quit 2>/dev/null
}

# A cada segundo, lê a CPU acumulada de app, banco, k6 e da máquina inteira.
# Lê direto do cgroup no host: não roda nada dentro dos containers e não disputa CPU com eles.
amostrar_cpu() {  # $1 = arquivo de saída
  local app db k6="" ts a d k h
  app=$(cgroup_dir "$(docker compose ps -q app)")
  db=$(cgroup_dir "$(docker compose ps -q db)")
  echo "epoch app_usec app_throttled db_usec db_throttled k6_usec host_busy host_total" > "$1"
  while :; do
    [ -z "$k6" ] && k6=$(cgroup_dir "$CONTAINER")
    ts=$(date +%s.%N)
    a=$(awk '/^usage_usec|^nr_throttled/{printf "%s ", $2}' "$app/cpu.stat" 2>/dev/null)
    d=$(awk '/^usage_usec|^nr_throttled/{printf "%s ", $2}' "$db/cpu.stat" 2>/dev/null)
    k=$( [ -n "$k6" ] && awk '/^usage_usec/{print $2}' "$k6/cpu.stat" 2>/dev/null || echo 0)
    # /proc/stat: user nice system idle iowait irq softirq steal
    h=$(awk '/^cpu /{print $2+$3+$4+$7+$8+$9, $2+$3+$4+$5+$6+$7+$8+$9}' /proc/stat)
    echo "$ts $a$d${k:-0} $h" >> "$1"
    sleep 1
  done
}

# Converte as amostras acumuladas em uso por segundo (em CPUs).
# t=0 na primeira amostra em que o container do k6 existe.
resumo_por_segundo() {  # $1 = amostras
  local t0
  t0=$(awk 'NR > 1 && $6 > 0 { print $1; exit }' "$1")
  [ -n "$t0" ] && echo "k6 começou em $(date -u -d "@${t0%.*}" +%H:%M:%S) UTC" >&2
  awk -v ncpu="$(nproc)" -v t0="${t0:-0}" '
    NR == 1 { next }
    NR > 2 && $1 >= t0 {
      dt = $1 - p1
      printf "%5.0f %6.2f %4d %6.2f %4d %6.2f %6.2f\n",
        $1 - t0,
        ($2 - p2) / 1e6 / dt, $3 - p3,
        ($4 - p4) / 1e6 / dt, $5 - p5,
        (($6 > 0 && p6 > 0) ? ($6 - p6) / 1e6 / dt : 0),
        ((($8 - p8) > 0) ? ncpu * ($7 - p7) / ($8 - p8) : 0)
    }
    { p1=$1; p2=$2; p3=$3; p4=$4; p5=$5; p6=$6; p7=$7; p8=$8 }
  ' "$1" | { echo "    t    app thr_a     db thr_d     k6   host  (CPUs; thr = períodos estrangulados no segundo)"; cat; }
}

echo ">> Subindo banco"
docker compose up -d db
until docker compose exec -T db pg_isready -U postgres -q; do sleep 1; done

echo ">> Subindo app (rebuild se o código mudou)"
docker compose up -d --build app || exit 1
for i in $(seq 1 60); do
  curl -sf -o /dev/null "http://localhost:8080/amigos?q=abc" && break
  [ "$i" = 60 ] && { echo "App não respondeu em 60 s"; docker compose logs --tail 20 app; exit 1; }
  sleep 1
done

echo ">> Repopulando banco"
psql_db -q < limpar-e-popular.sql || exit 1
psql_db -q -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements;" \
           -c "SELECT pg_stat_statements_reset();" > /dev/null || exit 1

cpu_stat app > "$RODADA/app-cpu-antes.txt"
cpu_stat db  > "$RODADA/db-cpu-antes.txt"
INICIO=$(date -u +%Y-%m-%dT%H:%M:%SZ)

echo ">> Rodando k6"
docker rm -f "$CONTAINER" >/dev/null 2>&1

# Perfil de CPU do app (pprof) por 30 s, perto da dobra da curva, ainda antes da saturação.
# Ajuste PPROF_INICIO se a capacidade mudar muito.
PPROF_INICIO=${PPROF_INICIO:-150}
( sleep "$PPROF_INICIO"
  curl -sf -o "$RODADA/app-cpu.pprof" "http://localhost:6060/debug/pprof/profile?seconds=30" \
    || echo "Falha ao capturar o perfil do app" ) &
PPROF_PID=$!
amostrar_cpu "$RODADA/cpu-amostras.txt" &
AMOSTRAS_PID=$!
# Sem --rm: o container precisa existir depois do teste para copiarmos o relatório
# -it só com terminal interativo (permite rodar o script de forma automatizada)
if [ -t 0 ]; then TTY_FLAGS=-it; else TTY_FLAGS=-T; fi
docker compose run $TTY_FLAGS --build --name "$CONTAINER" k6 run /scripts/teste-performance.js
STATUS=$?  # k6 sai com 99 quando um threshold é ultrapassado

kill "$AMOSTRAS_PID" 2>/dev/null
wait "$PPROF_PID" 2>/dev/null
cpu_stat app > "$RODADA/app-cpu-depois.txt"
cpu_stat db  > "$RODADA/db-cpu-depois.txt"

echo ">> Coletando resultados em $RODADA"
# docker cp grava o arquivo como o usuário do host (rootless ou rootful)
docker cp "$CONTAINER":/tmp/relatorio.html "$RODADA/relatorio.html" >/dev/null
docker rm "$CONTAINER" >/dev/null

docker compose logs --no-log-prefix --since "$INICIO" app 2>&1 | grep '\[Pool\]' > "$RODADA/pool.log"
# Autovacuum, autoanalyze e checkpoints durante o teste (horário em UTC)
docker compose logs --no-log-prefix --since "$INICIO" db > "$RODADA/postgres.log" 2>&1
# A linha "k6 começou em" vai para o fim do postgres.log, para alinhar os horários
resumo_por_segundo "$RODADA/cpu-amostras.txt" > "$RODADA/cpu-por-segundo.txt" 2>> "$RODADA/postgres.log"

psql_db > "$RODADA/pg_stat_statements.txt" <<'SQL'
SELECT calls,
       round(total_exec_time)                  AS exec_total_ms,
       round(mean_exec_time::numeric, 2)       AS exec_media_ms,
       round(total_plan_time)                  AS plan_total_ms,
       round(mean_plan_time::numeric, 2)       AS plan_media_ms,
       rows,
       left(regexp_replace(query, '\s+', ' ', 'g'), 150) AS query
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
ORDER BY total_exec_time + total_plan_time DESC
LIMIT 15;
SQL

# Funções que mais consumiram CPU no app: própria (flat) e acumulada com as que chamou (cum)
if [ -s "$RODADA/app-cpu.pprof" ]; then
  pprof_top() {  # $@ = opções do pprof
    if command -v go >/dev/null; then
      (cd /tmp && go tool pprof "$@" "$OLDPWD/$RODADA/app-cpu.pprof")
    else
      docker run --rm -v "$PWD/$RODADA":/r golang:1.25.7-alpine3.23 go tool pprof "$@" /r/app-cpu.pprof
    fi
  }
  { echo "### Por CPU própria (flat)"; pprof_top -top -nodecount=30
    echo; echo "### Por CPU acumulada (cum)"; pprof_top -top -cum -nodecount=30
  } > "$RODADA/app-pprof.txt" 2>&1
fi

# Diferença entre os cpu.stat de antes e depois
resumo_cpu() {  # $1 = serviço
  awk -v svc="$1" '
    FNR == NR { antes[$1] = $2; next }
    { depois[$1] = $2 }
    END {
      printf "%-4s CPU usada: %6.1f s | períodos: %5d | estrangulados: %5d (%.0f%%)\n",
        svc,
        (depois["usage_usec"] - antes["usage_usec"]) / 1e6,
        depois["nr_periods"] - antes["nr_periods"],
        depois["nr_throttled"] - antes["nr_throttled"],
        100 * (depois["nr_throttled"] - antes["nr_throttled"]) / (depois["nr_periods"] - antes["nr_periods"] + 1e-9)
    }' "$RODADA/$1-cpu-antes.txt" "$RODADA/$1-cpu-depois.txt"
}
{ resumo_cpu app; resumo_cpu db; } | tee "$RODADA/cpu-resumo.txt"

echo ">> Pronto: $RODADA"
exit $STATUS
