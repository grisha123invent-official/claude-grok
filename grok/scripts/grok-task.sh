#!/bin/bash
# Отдать одну задачу Grok без окна. Модель по умолчанию grok-4.7 (GROK_MODEL), раздумье не ниже medium.
# Настройки Claude (мосты, хуки, скиллы, правила) отключены, консоль запрещена, видна одна папка с копиями.
set -u
MODEL="${GROK_MODEL:-grok-4.7}"
TESTED=1.0.92
GROK="${GROK_BIN:-$HOME/.grok/bin/grok}"
BASE="${GROK_TASKS:-$HOME/.cache/grok-tasks}"
LIMIT="$(cd "$(dirname "$0")" && pwd)/grok-limit.py"
SESSIONS="${GROK_SESSIONS:-$HOME/.grok/sessions}"

usage() { cat >&2 <<'U'
grok-task.sh РЕЖИМ [-e medium|high|xhigh] [-f файл|папка]... [-o куда] [--dry] -p "задача"   (или -P файл-с-задачей)
  check     доступен ли Grok и сколько осталось лимита, без запроса к модели
  limit     только остаток лимита подписки
  ask       ответ по приложенным файлам: второе мнение, проверка, рутина (medium)
  research  поиск в интернете с источниками, файлы не нужны               (high)
  image     картинка; -f = исходник для правки                            (medium)
  code      черновик кода в копии файлов, на выходе изменения.diff        (high)
U
exit 2; }
die() { echo "СТОП: $*" >&2; exit 2; }
# timeout есть не на всех macOS: тогда gtimeout (brew install coreutils) или perl.
tmo() { local s=$1; shift
  if command -v timeout >/dev/null; then timeout "$s" "$@"
  elif command -v gtimeout >/dev/null; then gtimeout "$s" "$@"
  else T="$s" perl -e '$SIG{ALRM}=sub{kill "TERM",$p; sleep 1; kill "KILL",$p; exit 124}; $p=fork; if(!$p){exec @ARGV or exit 127} alarm $ENV{T}; waitpid $p,0; exit($?>>8)' "$@"; fi; }

envoff() {
  for v in AGENTS HOOKS MCPS RULES SKILLS; do export GROK_CLAUDE_${v}_ENABLED=false GROK_CURSOR_${v}_ENABLED=false; done
  export GROK_TELEMETRY_ENABLED=false GROK_TELEMETRY_TRACE_UPLOAD=false DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1
}
# Мосты и хуки Claude обязаны быть выключены, иначе не запускаем.
bridges() {
  local insp live
  insp="$("$GROK" inspect 2>/dev/null)"
  case "$insp" in *"MCP Servers"*Hooks*) ;; *) echo "grok inspect не ответил как раньше, проверить запреты нечем"; return 1 ;; esac
  live="$(printf '%s\n' "$insp" | awk '/^  [A-Z]/{s=$1" "$2} /└/ && (s ~ /^MCP/ || s ~ /^Hooks/) && !/\[disabled\]/ && !/\(none\)/')"
  [ -z "$live" ] || { echo "у Grok остались включённые мосты или хуки: $live"; return 1; }
}
# Остаток лимита подписки: невидимое окно Grok + /usage, модель не вызывается (~12 с).
limit() { [ -n "${GROK_NO_LIMIT:-}" ] && { echo "лимит не проверял"; return; }
  tmo 45 python3 -I "$LIMIT" --ru 2>/dev/null | grep -E '^осталось' || echo "лимит прочитать не удалось"; }
# Доступен ли напарник. Запрос модели не отправляется.
check() {
  local m why
  no() { echo "НЕДОСТУПЕН: $*"; exit 1; }
  [ -x "$GROK" ] || no "Grok не установлен ($GROK)"
  mkdir -p "$BASE/check" && cd "$BASE/check" || no "не создать $BASE/check"
  envoff; why="$(bridges)" || no "$why"
  # После простоя вход у Grok истекает: первый запрос его обновляет, но может ответить «не вошли». Повторяем раз.
  models_ok() { m="$(tmo 25 "$GROK" models 2>&1 < /dev/null)" && printf '%s\n' "$m" | grep -qiE 'logged in' \
    && ! printf '%s\n' "$m" | grep -qiE 'not logged in'; }
  models_ok || { sleep 3; models_ok; } || no "нет входа или сети: grok login"
  printf '%s\n' "$m" | grep -qE "(^|[ *-])$MODEL( |\$)" || no "в списке нет $MODEL"
  echo "ДОСТУПЕН: $MODEL, $("$GROK" --version 2>/dev/null | awk '{print $1" "$2}'), мосты и хуки выключены; $(limit)"
  exit 0
}

mode="${1:-}"; [ $# -gt 0 ] && shift
case "$mode" in
  check)    check ;;
  limit)    echo "Grok: $(limit)"; exit 0 ;;
  ask)      effort=medium; turns=30; limit=600 ;;
  research) effort=high;   turns=40; limit=1200 ;;
  image)    effort=medium; turns=10; limit=600 ;;
  code)     effort=high;   turns=50; limit=1500 ;;
  *) usage ;;
esac

prompt=""; out=""; dry=0; files=()
while [ $# -gt 0 ]; do
  case "$1" in
    -e) effort="${2:-}"; shift 2 ;;
    -f) files+=("${2:-}"); shift 2 ;;
    -o) out="${2:-}"; shift 2 ;;
    -p) prompt="${2:-}"; shift 2 ;;
    -P) [ -f "${2:-}" ] || die "нет файла с задачей: ${2:-}"; prompt="$(cat "$2")"; shift 2 ;;
    --dry) dry=1; shift ;;
    *) die "не знаю параметр: $1" ;;
  esac
done
case "$effort" in medium|high|xhigh) ;; *) die "раздумье «$effort» нельзя, минимум medium" ;; esac
[ -n "$prompt" ] || die "нет задачи (-p или -P)"
[ -x "$GROK" ] || die "Grok не найден: $GROK"
[ "$mode" = research ] && [ ${#files[@]} -gt 0 ] && die "research работает без файлов: с интернетом их не даём"

W="$BASE/$(date +%Y%m%d-%H%M%S)-$mode-$$"; mkdir -p "$W/work" || die "не создать $W"
for f in ${files[@]+"${files[@]}"}; do
  [ -e "$f" ] || die "нет файла: $f"
  case "$(basename "$f")" in .env*|*.pem|*.key|auth.json|id_rsa*|id_ed25519*) die "ключи и пароли не отдаём: $f" ;; esac
  rsync -aL --exclude .git --exclude node_modules --exclude '.env*' --exclude '*.pem' --exclude '*.key' \
    --exclude auth.json --exclude 'id_rsa*' --exclude 'id_ed25519*' --exclude .claude --exclude .grok --exclude .cursor \
    --exclude .agents --exclude .mcp.json --exclude 'CLAUDE*.md' --exclude 'AGENTS*.md' "${f%/}" "$W/work/" || die "не скопировать $f"
done
[ "$mode" = code ] && cp -R "$W/work" "$W/before"
if [ "$mode" = image ] && [ ${#files[@]} -gt 0 ]; then
  prompt="$prompt
Исходники: $(find "$W/work" -type f | tr '\n' ' ')"
fi
printf '%s\n' "$prompt" > "$W/zadacha.md"

envoff

RULES='Работай только с файлами в текущей рабочей папке. Документацию, настройки и файлы вне неё не ищи и не читай. Весь итоговый ответ дай последним сообщением.'
args=(-p "$prompt" --verbatim -m "$MODEL" --effort "$effort" --rules "$RULES" --deny Bash --deny 'mcp__*'
      --deny 'Read(~/.grok)' --deny 'Read(~/.grok/**)'
      --no-memory --no-subagents --no-plan --no-auto-update --sandbox strict --max-turns "$turns" --output-format json)
case "$mode" in
  ask)      args+=(--tools read_file,grep,list_dir --deny Edit --deny Write --disable-web-search) ;;
  research) args+=(--tools web_search,web_fetch --allow WebSearch --allow WebFetch --deny Read --deny Edit --deny Write) ;;
  image)    args+=(--tools image_gen,image_edit --always-approve --disable-web-search) ;;  # --deny Edit блокирует image_gen
  code)     args+=(--tools read_file,grep,list_dir,search_replace,write --permission-mode acceptEdits --allow Edit --allow Write --disable-web-search) ;;
esac
cd "$W/work" || die "нет $W/work"

why="$(bridges)" || die "$why"
v="$("$GROK" --version 2>/dev/null | awk '{print $2}')"
[ "$v" = "$TESTED" ] || echo "Внимание: Grok $v, проверялось на $TESTED" >&2

if [ $dry = 1 ]; then printf '%q ' "$GROK" "${args[@]}"; echo; echo "папка: $W"; exit 0; fi

t0=$(date +%s)
tmo "$limit" "$GROK" "${args[@]}" > "$W/out.json" 2> "$W/err.txt" < /dev/null; rc=$?
sec=$(( $(date +%s) - t0 ))
[ $rc -eq 124 ] && die "не уложился в $limit с; следы в $W"
if [ $rc -ne 0 ] && grep -q '"stopReason": *"max_turn_requests"' "$W/out.json" 2>/dev/null; then
  python3 -I -c "import json,sys;d=json.load(open(sys.argv[1]));print(d.get('text') or '');sys.stderr.write('[ОБОРВАН на лимите %s ходов, \$%.4f; выше — что успел]\n'%(sys.argv[2],d.get('total_cost_usd') or 0))" "$W/out.json" "$turns"
  printf '%s\t%s\t%s\t%sс\tОБОРВАН\t%s\n' "$(date '+%Y-%m-%d %H:%M')" "$mode" "$effort" "$sec" "$W" >> "$BASE/log.tsv"; exit 4
fi
[ $rc -eq 0 ] || { tail -15 "$W/err.txt" "$W/out.json" >&2; die "Grok вернул ошибку $rc; следы в $W"; }

sid="$(W="$W" MODEL="$MODEL" MODE="$mode" EFFORT="$effort" SEC="$sec" BASE="$BASE" python3 -I - <<'PY'
import json, os, sys, time
W, e = os.environ['W'], os.environ
try: d = json.load(open(W + '/out.json'))
except Exception as x: sys.exit('СТОП: ответ Grok не разобрать: %s' % x)
text = d.get('text') or d.get('result') or ''
open(W + '/otvet.md', 'w').write(text + '\n')
models = list((d.get('modelUsage') or {}).keys())
want = e['MODEL']
ok = lambda m: m.startswith(want) and ('fast' not in m or 'fast' in want)
bad = [m for m in models if m.startswith('grok-') and not ok(m)]
if bad or not any(ok(m) for m in models):
    sys.exit('СТОП: отвечала не %s, а %s; ответ лежит в %s' % (want, models, W))
cost = d.get('total_cost_usd') or 0
line = '%s\t%s\t%s\t%sс\t$%.4f\t%s' % (time.strftime('%Y-%m-%d %H:%M'), e['MODE'], e['EFFORT'], e['SEC'], cost, W)
open(W + '/log-line', 'w').write(line)
sys.stderr.write('[%s %s, %s с, стоп: %s]\n[папка: %s]\n' % (want, e['EFFORT'], e['SEC'], d.get('stopReason'), W))
print(d.get('sessionId') or '')
PY
)" || exit 3
cat "$W/otvet.md"
grep -v '^$' "$W/err.txt" | head -8 >&2
lim="$(limit)"; echo "[лимит Grok: $lim]" >&2
printf '%s\t%s\n' "$(cat "$W/log-line")" "$lim" >> "$BASE/log.tsv"

if [ "$mode" = code ]; then
  ( cd "$W" && diff -ruN before work > izmeneniya.diff ); echo "[изменения: $W/izmeneniya.diff, строк $(wc -l < "$W/izmeneniya.diff" | tr -d ' ')]"
fi
if [ "$mode" = image ]; then
  dst="${out:-$W/out}"; case "$dst" in /*) ;; *) dst="$OLDPWD/$dst" ;; esac; mkdir -p "$dst"; n=0
  while IFS= read -r i; do cp "$i" "$dst/$(basename "$W")-$(basename "$i")" && n=$((n+1)) && echo "[картинка: $dst/$(basename "$W")-$(basename "$i")]"; done \
    < <(find "$SESSIONS" -path "*${sid:-нет-сессии}*" -type f \( -name '*.jpg' -o -name '*.jpeg' -o -name '*.png' -o -name '*.webp' \) 2>/dev/null)
  [ $n -gt 0 ] || die "картинка не найдена; ответ в $W/otvet.md"
elif [ -n "$out" ]; then cp "$W/otvet.md" "$out" && echo "[ответ: $out]"; fi
