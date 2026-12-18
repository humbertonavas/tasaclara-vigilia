#!/usr/bin/env bash
# Sonda única de la vigilia externa de Tasa Pana (https://tasapana.com/push/salud.php).
#
# Códigos de salida:
#   0 = sitio accesible y todas las métricas sanas (escribe resultado=ok en --salida)
#   1 = fallo real del sitio/datos o error inesperado (alerta inmediata)
#   2 = sin respuesta JSON válida tras agotar intentos en este runner, SOLO con
#       --permitir-relevo (escribe resultado=sin-respuesta en --salida)
set -uo pipefail

SITIO="${SITIO:-https://tasapana.com}"
CURL_BIN="${CURL_BIN:-curl}"
PYTHON_BIN="${PYTHON_BIN:-python3}"
UA="${UA:-Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0 Mobile Safari/537.36}"
ESPERAS_STR="${ESPERAS_STR:-15 30 0}"
ESPERA_REPARACION="${ESPERA_REPARACION:-60}"
ESPERA_DESCONOCIDO="${ESPERA_DESCONOCIDO:-120}"

PERMITIR_RELEVO=0
ARCHIVO_SALIDA=""

while [ $# -gt 0 ]; do
  case "$1" in
    --permitir-relevo)
      PERMITIR_RELEVO=1
      shift
      ;;
    --salida)
      if [ $# -lt 2 ]; then
        echo "::error::Falta el argumento de --salida"
        exit 1
      fi
      ARCHIVO_SALIDA="$2"
      shift 2
      ;;
    *)
      echo "::error::Opción no reconocida"
      exit 1
      ;;
  esac
done

TMP_BODY="$(mktemp)"
TMP_ULTIMA="$(mktemp)"
trap 'rm -f "$TMP_BODY" "$TMP_ULTIMA"' EXIT

escribir_salida() {
  if [ -n "$ARCHIVO_SALIDA" ]; then
    printf 'resultado=%s\n' "$1" > "$ARCHIVO_SALIDA" || {
      echo "::error::No se pudo escribir el archivo de salida."
      return 1
    }
  fi
}

# Clasifica la respuesta cruda: error-servidor | ok | sin-respuesta
clasificar_cuerpo() {
  local archivo="$1" http="$2"
  "$PYTHON_BIN" - "$archivo" "$http" << 'PY'
import json, sys

path, http = sys.argv[1], sys.argv[2]
try:
    raw = open(path, 'r', encoding='utf-8').read()
    def bad_const(_):
        raise ValueError('bad constant')
    obj = json.loads(raw, parse_constant=bad_const)
except Exception:
    print('sin-respuesta')
    sys.exit(0)

if not isinstance(obj, dict):
    print('sin-respuesta')
    sys.exit(0)

if http == '503' and obj.get('ok') is False and obj.get('error') == 'no disponible':
    print('error-servidor')
elif http in ('200', '503') and 'tasasEdadMin' in obj:
    print('ok')
else:
    print('sin-respuesta')
PY
}

CONSULTA_ESTADO=""
TIENE_ULTIMA=0
ULTIMA_HTTP=""

consultar() {
  local etiqueta="$1"
  local meta curl_rc http tipo tipo_limpio clase
  : > "$TMP_BODY"
  meta=$("$CURL_BIN" -sS --connect-timeout 15 --max-time 30 \
    -A "$UA" -H 'Accept: application/json' \
    -o "$TMP_BODY" -w '%{http_code}\t%{content_type}' \
    "$SITIO/push/salud.php" 2>/dev/null)
  curl_rc=$?
  http="${meta%%$'\t'*}"
  tipo="${meta#*$'\t'}"
  if [ "$meta" = "$http" ]; then tipo=""; fi
  http="$(printf '%s' "$http" | tr -cd '0-9' | cut -c1-3)"
  [ -n "$http" ] || http="000"
  tipo_limpio="$(printf '%s' "$tipo" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9/._; -' | cut -c1-80)"

  if [ "$curl_rc" -eq 0 ] && [[ "$tipo_limpio" == *application/json* ]]; then
    clase="$(clasificar_cuerpo "$TMP_BODY" "$http")"
    if [ "$clase" = "ok" ]; then
      cp "$TMP_BODY" "$TMP_ULTIMA"
      TIENE_ULTIMA=1
      ULTIMA_HTTP="$http"
      CONSULTA_ESTADO="ok"
      return 0
    fi
    if [ "$clase" = "error-servidor" ]; then
      CONSULTA_ESTADO="error-servidor"
      echo "::error::salud.php respondió 503 (no disponible): revisar carpetas compartidas en el servidor."
      return 1
    fi
  fi

  echo "$etiqueta sin respuesta JSON válida (curl=$curl_rc http=$http tipo=${tipo_limpio:-desconocido})"
  CONSULTA_ESTADO="sin-respuesta"
  return 2
}

# Devuelve 0 si tasas > 30 o divisas > 360 o inválidas (requiere segunda lectura tras autorreparación).
necesita_relectura_edades() {
  "$PYTHON_BIN" - "$TMP_ULTIMA" << 'PY'
import json, sys
obj = json.load(open(sys.argv[1], 'r', encoding='utf-8'))
t = obj.get('tasasEdadMin')
d = obj.get('divisasEdadMin')
t_ok = type(t) is int and 0 <= t <= 30
d_ok = type(d) is int and 0 <= d <= 360
sys.exit(0 if (not t_ok or not d_ok) else 1)
PY
}

# Devuelve 0 si bcvIncierto == "desconocido" o salud reporta revisión en curso.
es_bcv_desconocido() {
  "$PYTHON_BIN" - "$TMP_ULTIMA" << 'PY'
import json, sys
obj = json.load(open(sys.argv[1], 'r', encoding='utf-8'))
sys.exit(0 if (obj.get('bcvIncierto') == 'desconocido' or obj.get('cron') == 'revisión en curso') else 1)
PY
}

# Validador único y estricto sobre una sola respuesta final.
evaluar_respuesta() {
  "$PYTHON_BIN" - "$TMP_ULTIMA" "$ULTIMA_HTTP" << 'PY'
import json, re, sys

def sanear(val, fallback='?'):
    if not isinstance(val, str):
        val = fallback if val is None else str(val)
    val = re.sub(r'[\r\n\t]+', ' ', val)
    # Lista blanca estricta: impide tanto `::` como `##[` (comandos heredados de Actions) y controles.
    val = re.sub(r'[^A-Za-z0-9 áéíóúÁÉÍÓÚñÑüÜ.,;()/_-]', '', val)
    return val.strip()[:120] or fallback

def es_entero_rango(v, lo, hi):
    return type(v) is int and lo <= v <= hi

http_final = sys.argv[2] if len(sys.argv) > 2 else ''
try:
    def bad_const(_):
        raise ValueError('bad constant')
    obj = json.loads(open(sys.argv[1], 'r', encoding='utf-8').read(), parse_constant=bad_const)
except Exception:
    print('::error::No se pudo interpretar la respuesta final de salud.php.')
    sys.exit(1)

if not isinstance(obj, dict):
    print('::error::Respuesta final de salud.php no es un objeto JSON.')
    sys.exit(1)

cron = sanear(obj.get('cron') if isinstance(obj.get('cron'), str) else '?')
ingesta = sanear(obj.get('ingesta') if isinstance(obj.get('ingesta'), str) else '?')

if http_final != '200' or obj.get('ok') is not True or cron == 'revisión en curso':
    print(f'::error::salud.php reportó fallo o estado no verificable del vigilante (http={http_final or "?"}, ok={obj.get("ok")}, cron={cron}, ingesta={ingesta}).')
    sys.exit(1)

tasas = obj.get('tasasEdadMin')
divisas = obj.get('divisasEdadMin')
bcv = obj.get('bcvDirectoEdadMin')
fv = obj.get('bcvFechaValorDias')

if not es_entero_rango(tasas, 0, 999_999_999):
    print(f'::error::salud.php devolvió tasasEdadMin ausente o inválido (cron: {cron}, ingesta: {ingesta}).')
    sys.exit(1)
if not es_entero_rango(divisas, 0, 999_999_999):
    print(f'::error::salud.php devolvió divisasEdadMin ausente o inválido (cron: {cron}, ingesta: {ingesta}).')
    sys.exit(1)
if not es_entero_rango(bcv, 0, 999_999_999):
    print('::error::salud.php devolvió bcvDirectoEdadMin ausente o inválido: revisar lectura directa del BCV.')
    sys.exit(1)
if not es_entero_rango(fv, -999_999, 999_999):
    print('::error::salud.php devolvió bcvFechaValorDias ausente o inválido: revisar marca del BCV.')
    sys.exit(1)
if 'bcvIncierto' not in obj:
    print('::error::salud.php no incluye bcvIncierto: respuesta incompleta.')
    sys.exit(1)

incierto = obj['bcvIncierto']
incierto_txt = 'confirmada (null)' if incierto is None else sanear(incierto, 'ilegible')

print(f'Resumen: tasas={tasas}m · divisas={divisas}m · bcvDirecto={bcv}m · fv={fv}d · bcvHoy={incierto_txt} · cron={cron} · ingesta={ingesta}')

if tasas > 30:
    print(f'::error::Las tasas de Tasa Pana llevan {tasas} minutos sin actualizarse (cron: {cron}, ingesta: {ingesta}).')
    sys.exit(1)
if divisas > 360:
    print(f'::error::Las divisas del mundo llevan {divisas} minutos sin actualizarse.')
    sys.exit(1)
if bcv > 720:
    print(f"::error::El sitio del BCV lleva {bcv} minutos sin leerse directamente: el euro BCV y la próxima Fecha Valor están congelados. Mirar 'aviso BCV' en ingesta.log.")
    sys.exit(1)
if fv > 7:
    print(f'::error::La Fecha Valor del BCV tiene {fv} días: el BCV no publica una nueva o no se está leyendo.')
    sys.exit(1)
if fv < -10:
    print(f'::error::La Fecha Valor del BCV está {-fv} días en el futuro: la marca del BCV no es creíble.')
    sys.exit(1)
if incierto is not None:
    print(f"::error::La tasa del BCV de hoy NO está confirmada ({incierto_txt}): la app la muestra rotulada «sin confirmar». Mirar 'aviso BCV' y 'archivo oficial' en ingesta.log.")
    sys.exit(1)

sys.exit(0)
PY
}

# 1) Intentos de conexión en este runner.
read -r -a ESPERAS <<< "$ESPERAS_STR"
intento=0
for espera in "${ESPERAS[@]}"; do
  intento=$((intento + 1))
  consultar "intento $intento"
  case "$CONSULTA_ESTADO" in
    ok) break ;;
    error-servidor) exit 1 ;;
    sin-respuesta)
      if [[ "$espera" =~ ^[0-9]+$ ]] && [ "$espera" -gt 0 ]; then
        echo "se reintenta en ${espera}s"
        sleep "$espera"
      fi
      ;;
  esac
done

if [ "$TIENE_ULTIMA" -ne 1 ]; then
  if [ "$PERMITIR_RELEVO" -eq 1 ]; then
    echo "::warning::salud.php no respondió en este runner tras $intento intentos; se confirmará desde otro runner independiente."
    escribir_salida "sin-respuesta" || exit 1
    exit 2
  fi
  echo "::error::salud.php inaccesible desde GitHub Actions tras agotar los runners de confirmación."
  exit 1
fi

# 2) Si tasas o divisas vienen vencidas, dar una ventana para autorreparación y releer.
if necesita_relectura_edades; then
  echo "Tasas o divisas vencidas/ausentes en primera lectura; esperando ${ESPERA_REPARACION}s para segunda lectura"
  [ "$ESPERA_REPARACION" -gt 0 ] && sleep "$ESPERA_REPARACION"
  consultar "segunda lectura" || true
  if [ "$CONSULTA_ESTADO" = "error-servidor" ]; then exit 1; fi
fi

# 3) Si bcvIncierto == "desconocido" (00:01 o vuelta en curso), hasta 3 relecturas.
for r in 1 2 3; do
  es_bcv_desconocido || break
  echo "Estado del BCV de hoy aún desconocido; se relee en ${ESPERA_DESCONOCIDO}s ($r/3)"
  [ "$ESPERA_DESCONOCIDO" -gt 0 ] && sleep "$ESPERA_DESCONOCIDO"
  consultar "relectura BCV $r/3" || true
  if [ "$CONSULTA_ESTADO" = "error-servidor" ]; then exit 1; fi
done

# 4) Validación unificada de TODOS los campos sobre la misma respuesta final.
if evaluar_respuesta; then
  escribir_salida "ok" || exit 1
  exit 0
fi

exit 1
