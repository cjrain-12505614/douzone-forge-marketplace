#!/usr/bin/env bash
# douzone-forge — GitLab 동기화 엔진 (dz-gitlab-sync)
#
# 목적:
#   비개발자 사용자도 세션 시작/종료 시 GitLab(중앙 원격 저장소)과 안전하게 최신화한다.
#     - pull 모드 : 원격 변경 받기만 (세션 시작용)
#     - sync 모드 : 자동 커밋 → 원격 받기 → 올리기 (세션 종료/중간 정리용)
#                   단 세션 종료(SessionEnd) 훅에서는 자동 커밋까지만 (v1.36.0 — 1.5초 제한에 받기가 끊기는 사고 방지)
#   충돌이 나면 누적 기록(history/_timeline.md)에 한해 양쪽 줄을 모두 살려 합치고(v1.37.0 양쪽 추가 · v1.38.0 한쪽 삭제),
#   그 밖의 충돌은 자동 병합하지 않고 멈춘다. 멈출 때는 변경을 백업 브랜치에 보관하고 "관리자에게 문의" 안내를 띄운다.
#   어떤 경우에도 사용자 변경을 버리지 않는다 — 데이터 보존이 최우선.
#
# 정책 SSoT(단일 출처): 규칙/프로세스/Forge-GitLab-운영가이드.md
#
# 사용:
#   dz-gitlab-sync.sh [pull|sync]        # 인자 없으면 sync
#   DZ_SYNC_DRYRUN=1 dz-gitlab-sync.sh   # 시늉만(실제 커밋/push 안 함) — 검증용
#   DZ_SYNC_CONNECT_TIMEOUT=5            # 원격 도달성 선점검 타임아웃(초). 무응답이면 오프라인 처리(기본 5).
#   DZ_SYNC_GIT_TIMEOUT=15              # git 전송 저속 지속 한도(초, 연결 후 정체 대비, 기본 15).
#   DZ_SYNC_AUTORESOLVE=1               # 미해결(unmerged) 충돌 자동 복구 (1=켬 기본, 0=끔 — 끄면 안내만).
#   DZ_SYNC_AUTOMERGE=1                 # 누적 기록(타임라인) 자동 병합 (v1.37.0, 1=켬 기본, 0=끔 — 종전처럼 멈춤).
#   DZ_SYNC_ALLOW_TIMELINE_DELETE=0     # 1=타임라인의 기존 줄을 지운 커밋도 올린다 (v1.38.0, 의도한 삭제일 때만 한 번).
#   DZ_SYNC_ALERT=1                     # 연속 실패 환기 (1=켬 기본, 0=끔).
#   DZ_SYNC_FAIL_STREAK_N=3             # 몇 회 연속 실패에서 환기할지 (기본 3).
#   DZ_SYNC_ALERT_MIN_GAP=3600          # 환기 재발신 최소 간격(초, 기본 1시간 — 계속 실패해도 시끄럽지 않게).
#   DZ_SYNC_ALERT_CMD=/경로/alert.sh    # 환기를 밖으로 보낼 명령(메시지를 첫 인자로 받는다).
#                                       #   미지정이면 ~/.claude/dz-sync-alert.sh 를 쓰고, 그것도 없으면 화면 고지만 한다.
#                                       #   ⛔ 플러그인에는 어떤 웹훅·토큰도 담지 않는다 — 발신 수단은 각자 개인 영역에 둔다.
#   DZ_SYNC_ALERT_ESCALATE_AFTER=10800  # 첫 실패부터 이 초(기본 3시간)가 지나면 한 번 「관리자 조치 필요」로 승격 발신 (v1.35.0).
#   DZ_SYNC_REVERT_FILES_MIN=2          # 「원격에 없는 내 작업」이 이 개수 이상 지워지거나 이전 판으로 돌아가면 자동 커밋 중단 (v1.35.0).
#   DZ_SYNC_RUNLOCK=1                   # 같은 저장소 동시 실행 잠금 (v1.34.0, 1=켬 기본, 0=끔).
#   DZ_SYNC_RUNLOCK_MAX_AGE=900         # 잠금을 잡은 실행이 살아 있어도 이 초를 넘으면 죽은 잠금으로 보고 회수(기본 15분).
#   DZ_SYNC_SESSIONEND_PULL=0           # 1=세션 종료(SessionEnd)에서도 받기·올리기 (v1.36.0 부터 기본 0 = 로컬 커밋까지만).
#
# 안전 가드:
#   - git 레포가 아니면 건너뜀
#   - 원격(origin)이 douzone-forge 가 아니면 건너뜀 (오작동 방지)
#   - 분리된 HEAD(브랜치 없는 상태)면 건너뜀
#   - 원격 도달 불가(망 밖)면 git 네트워크 명령을 부르지 않고 즉시 보존 (세션 시작 지연 방지)
#   - 항상 exit 0 — 세션 시작/종료를 막지 않는다 (문제는 메시지로만 알림)
#
set -uo pipefail

MODE="${1:-sync}"
DRYRUN="${DZ_SYNC_DRYRUN:-0}"
AUTORESOLVE="${DZ_SYNC_AUTORESOLVE:-1}"
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"
CONNECT_TIMEOUT="${DZ_SYNC_CONNECT_TIMEOUT:-5}"
GIT_LOWSPEED_TIME="${DZ_SYNC_GIT_TIMEOUT:-15}"
LOCKCLEAN="${DZ_SYNC_LOCKCLEAN:-1}"        # 죽은 잠금 자동 청소 (v1.17.0) — 끄기: 0
LOCK_MIN_AGE="${DZ_SYNC_LOCK_MIN_AGE:-60}" # 이 초 이상 오래된 잠금만 제거(실행 중 작업 오인 방지)
AHEAD_WARN="${DZ_SYNC_AHEAD_WARN:-3}"      # 미푸시 커밋이 이 수 이상 쌓이면 눈에 띄는 경고
ALERT="${DZ_SYNC_ALERT:-1}"                 # 연속 실패 환기 (v1.28.0) — 끄기: 0
ALERT_N="${DZ_SYNC_FAIL_STREAK_N:-3}"      # 이 횟수 연속 실패에서 환기
LITMUSCHK="${DZ_SYNC_LITMUS_CHECK:-1}"      # 계측 파이프라인 점검 (v1.28.1) — 끄기: 0
CHECK_GAP="${DZ_SYNC_CHECK_GAP:-86400}"     # 같은 점검을 다시 알리기까지 최소 간격(초)
GAP_WARN="${DZ_SYNC_GAP_WARN:-20}"          # 리트머스가 놓친 커밋이 이 수 이상이면 알림
AUTOHEAL="${DZ_SYNC_AUTOHEAL:-a}"           # 고착 자동 복구 (v1.29.0) — 0=끔 · a=A등급(껍데기)만
ALERT_MIN_GAP="${DZ_SYNC_ALERT_MIN_GAP:-3600}"  # 환기 재발신 최소 간격(초)
ALERT_ESCALATE_AFTER="${DZ_SYNC_ALERT_ESCALATE_AFTER:-10800}"  # 첫 실패부터 이 초가 지나면 한 번 「관리자 조치 필요」로 승격 (v1.35.0)
PULL_ERR=""; ERR_KIND=""; ERR_HINT=""   # 오류 사유 분류용 (v1.17.0)

cd "$PROJECT_DIR" 2>/dev/null || { echo "[dz-sync] 대상 폴더 접근 불가: $PROJECT_DIR"; exit 0; }

# ---- 로그 (개인 영역 _개인/ 에만 — GitLab 동기화 미대상) ----
LOG_DIR="$PROJECT_DIR/_개인"
LOG_FILE="$LOG_DIR/sync-log.md"
say() { echo "[dz-sync] $*"; }
record() {
  [ -d "$LOG_DIR" ] || return 0
  printf -- "- %s | %s\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE" 2>/dev/null || true
}

# ---- 연속 실패 환기 (v1.28.0 — 차민수 수석 지시 2026-09-07) ----
# 계기: 2026-09-07 실사고 — 같은 파일 끝을 무인 루틴과 대화형 세션이 각각 이어 붙여
#   10:24~16:22 약 6시간, 18회 연속 같은 지점에서 멈췄다. 실제 피해는 충돌 자체가 아니라
#   그 6시간 동안 아무도 몰랐다는 것이다. 진단: 참고자료/리포트/2026-09-07-공용forge-동기화-18회연속충돌-진단.md
#
# ⛔ 왜 sync-log.md 로 세지 않는가: 그 로그는 여러 기기 줄이 union 병합으로 섞여
#   시간순이 깨진다(2026-09-07 실측 — 16:49:36 뒤에 16:49:33 이 온다). 로그로 연속을
#   세면 다른 기기의 성공 줄에 끊겨 오판한다. 그래서 클론별 상태 파일을 쓴다.
#   .git/ 안에 두면 ① 클론(기기)별로 갈리고 ② git 추적도 되지 않는다.
_streak_file() {
  local gd
  gd="$(git rev-parse --git-dir 2>/dev/null)" || return 1
  [ -n "$gd" ] || return 1
  printf '%s/dz-sync-fail-streak' "$gd"
}

# 동기화가 끝까지 성공했을 때만 부른다 (받기만 성공한 상태는 아직 성공이 아니다)
fail_streak_reset() {
  local f
  f="$(_streak_file)" || return 0
  [ -f "$f" ] || return 0
  rm -f "$f" 2>/dev/null || true
}

# $1 = 실패 종류(사람이 읽는 짧은 말)
# ⛔ 오프라인(망 밖)은 실패가 아니다 — 여기서 부르지 않는다. 사무실 밖에서 일하는 날마다
#    환기가 쏟아지면 정작 봐야 할 때 안 보게 된다.
fail_streak_bump() {
  [ "$ALERT" = "1" ] || return 0
  local f n last kind now first esc esc_now=0
  f="$(_streak_file)" || return 0
  n=0; last=0; first=0; esc=0
  if [ -f "$f" ]; then
    # 형식: 횟수|마지막 환기|원인|첫 실패 시각|승격 여부 (v1.35.0 에서 뒤 두 칸 추가 — 옛 세 칸 파일도 읽는다)
    IFS='|' read -r n last _ first esc < "$f" 2>/dev/null || true
  fi
  case "${n:-}" in ''|*[!0-9]*) n=0 ;; esac
  case "${last:-}" in ''|*[!0-9]*) last=0 ;; esac
  case "${first:-}" in ''|*[!0-9]*) first=0 ;; esac
  case "${esc:-}" in 1) : ;; *) esc=0 ;; esac
  n=$((n+1))
  now="$(date +%s 2>/dev/null || echo 0)"
  [ "$first" -gt 0 ] || first="$now"
  kind="${1:-실패}"
  # 문턱 미달 — 세어만 둔다
  if [ "$n" -lt "$ALERT_N" ]; then
    printf '%s|%s|%s|%s|%s\n' "$n" "$last" "$kind" "$first" "$esc" > "$f" 2>/dev/null || true
    return 0
  fi
  # 방치 승격 (v1.35.0) — 첫 실패로부터 ALERT_ESCALATE_AFTER(기본 3시간)가 지났는데 아직 승격 전이면
  #   재발신 간격과 무관하게 **한 번** 「관리자 조치 필요」로 보낸다.
  #   계기: 2026-11-27 A1 — 같은 문구가 매시 6번 나갔지만 7시간 동안 아무도 움직이지 않았다.
  if [ "$esc" = 0 ] && [ "$now" -gt 0 ] && [ $((now - first)) -ge "$ALERT_ESCALATE_AFTER" ]; then
    esc=1; esc_now=1
  elif [ "$last" -gt 0 ] && [ "$now" -gt 0 ] && [ $((now - last)) -lt "$ALERT_MIN_GAP" ]; then
    # 문턱 도달 — 첫 도달이거나 마지막 환기로부터 충분히 지났을 때만 보낸다
    printf '%s|%s|%s|%s|%s\n' "$n" "$last" "$kind" "$first" "$esc" > "$f" 2>/dev/null || true
    return 0
  fi
  printf '%s|%s|%s|%s|%s\n' "$n" "$now" "$kind" "$first" "$esc" > "$f" 2>/dev/null || true
  alert_dispatch "$n" "$kind" "$first" "$esc_now"
}

# 「원격에 아직 없는 내 커밋」 수와 가장 오래된 커밋 시각 — 경보에 「무엇이 걸려 있는지」를 싣는다 (v1.35.0)
#   멈춘 리베이스면 내 작업 원본은 orig-head 에 있다(_stall_detail 과 같은 셈법 — 이중 계산 없음).
_unpushed_summary() {
  local bn d oh cnt old
  bn="${BRANCH:-}"
  d="$(git rev-parse --git-path rebase-merge 2>/dev/null || true)"
  [ -n "$d" ] && [ -d "$d" ] || d="$(git rev-parse --git-path rebase-apply 2>/dev/null || true)"
  [ -n "$d" ] && [ -d "$d" ] || d=""
  if [ -z "$bn" ] && [ -n "$d" ] && [ -f "$d/head-name" ]; then bn="$(sed 's#^refs/heads/##' "$d/head-name" 2>/dev/null)"; fi
  [ -n "$bn" ] || bn="main"
  git rev-parse -q --verify "refs/remotes/origin/$bn" >/dev/null 2>&1 || { printf '원격 미반영 ?건'; return 0; }
  set -- HEAD
  [ -n "$d" ] && [ -f "$d/orig-head" ] && oh="$(cat "$d/orig-head" 2>/dev/null)" && [ -n "$oh" ] && set -- "$oh"
  git rev-parse -q --verify "refs/heads/$bn" >/dev/null 2>&1 && set -- "$@" "refs/heads/$bn"
  cnt="$(git rev-list --count "$@" "^refs/remotes/origin/$bn" 2>/dev/null || echo '?')"
  old="$(git log --format=%cd --date=format:'%m-%d %H:%M' "$@" "^refs/remotes/origin/$bn" 2>/dev/null | tail -1)"
  printf '원격 미반영 %s건%s' "$cnt" "${old:+(가장 오래된 커밋 $old)}"
}
_ago() {   # $1=유닉스 시각 → 「N시간 M분」
  local s=$(( $(date +%s) - ${1:-0} )); [ "$s" -ge 0 ] || s=0
  if [ "$s" -ge 3600 ]; then printf '%s시간 %s분' $((s/3600)) $(((s%3600)/60)); else printf '%s분' $((s/60)); fi
}

# 화면에 반드시 고지하고, 발신 수단이 있으면 밖으로도 보낸다.
# 발신 실패가 동기화를 막지 않는다 (항상 0으로 끝낸다).
# $1=횟수 $2=원인 $3=첫 실패 시각 $4=1 이면 방치 승격
alert_dispatch() {
  local n="$1" kind="$2" first="${3:-0}" escnow="${4:-0}" cmd msg who unp since head
  who="${WHO:-$(git config user.name 2>/dev/null || echo '?')}"
  unp="$(_unpushed_summary)"
  since=""; [ "$first" -gt 0 ] 2>/dev/null && since="멈춘 지 $(_ago "$first")"
  head=""; [ "$escnow" = 1 ] && head="⏫ $(( ALERT_ESCALATE_AFTER / 3600 ))시간 넘게 방치 — 관리자 조치 필요 · "
  say "🚨 ${head}동기화가 ${n}회 연속 실패했습니다 — 방치되고 있습니다 (마지막 원인: ${kind})"
  say "   ${unp}${since:+ · ${since}} · 사용자 ${who} · 저장소 ${PROJECT_DIR}"
  say "   확인: git status -sb · git log origin/${BRANCH:-main}..HEAD --oneline · 로그 _개인/sync-log.md"
  say "   복구: 규칙/프로세스/Forge-GitLab-운영가이드.md §6"
  record "ALERT ${head}연속 실패 ${n}회 [${kind}] · ${unp}${since:+ · ${since}} · 발신 ${RUN_WHO:-?}"
  [ "$DRYRUN" = "1" ] && { echo "    (dryrun) 환기 발신 생략"; return 0; }
  cmd="${DZ_SYNC_ALERT_CMD:-}"
  if [ -z "$cmd" ] && [ -x "$HOME/.claude/dz-sync-alert.sh" ]; then cmd="$HOME/.claude/dz-sync-alert.sh"; fi
  [ -n "$cmd" ] && [ -x "$cmd" ] || return 0
  msg="[forge 동기화] ${head}${n}회 연속 실패 — ${kind} · ${unp}${since:+ · ${since}} · 사용자 ${who} · 발신 ${RUN_WHO:-?} · ${PROJECT_DIR}"
  if "$cmd" "$msg" >/dev/null 2>&1; then
    record "ALERT 발신 OK ($(basename "$cmd"))"
  else
    say "   (환기 발신은 실패했습니다 — 화면 고지만 남습니다)"
    record "ALERT 발신 FAIL ($(basename "$cmd"))"
  fi
  return 0
}

# ---- 안전 가드 ----
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { say "git 레포 아님 — 건너뜀"; exit 0; }
ORIGIN="$(git remote get-url origin 2>/dev/null || true)"
case "$ORIGIN" in
  *douzone-forge*) : ;;
  *) say "origin 이 douzone-forge 가 아님 — 안전상 건너뜀: ${ORIGIN:-(없음)}"; exit 0 ;;
esac

# ---- 0.2 같은 저장소 동시 실행 잠금 (v1.34.0, 2026-11-27 신설) ----------------------------
# 계기(실측 2026-11-27 A1): 한 PC 에서 대화 세션·매시 예약 루틴 여러 개가 같은 저장소에 이 훅을 동시에 돌린다.
#   16:14:10 두 실행이 동시에 받기를 하다 한쪽이 `fatal: Cannot rebase onto multiple branches` 로 실패했고,
#   같은 날 받기 두 건이 중간에 죽어 ① 작업트리만 원격 옛 판으로 덮고(→ 11:09 자동 커밋이 미반영 작업 20개 파일 삭제)
#   ② 분리된 HEAD 를 남겼다(→ 4시간 40분 동기화 정지). 엔진에는 동시 실행을 막는 장치가 없었다.
#   진단: 워크스페이스 참고자료/리포트/2026-11-27-A1-forge-로컬병합커밋-rebase받기-영구충돌-분리HEAD-진단.md
# 방식: .git/dz-sync.run 디렉터리를 mkdir 로 원자적으로 잡는다. 이미 있으면 주인 PID 가 살아 있고
#   MAX_AGE 안쪽일 때만 「실행 중」으로 보고 이번 회차를 건너뛴다(실패로 세지 않는다 — 다음 턴에 다시 돈다).
#   주인이 죽었거나(SIGKILL 로 trap 이 못 돌았을 때) 너무 오래됐으면 회수한다.
RUNLOCK="${DZ_SYNC_RUNLOCK:-1}"
RUNLOCK_MAX_AGE="${DZ_SYNC_RUNLOCK_MAX_AGE:-900}"
RUNLOCK_DIR=""

# ---- 0.2.1 실행 주체 기록 (v1.35.0, 2026-11-27 신설) ----
# 계기: 11-27 A1 에서 받기가 두 번 중간에 죽었는데 **어느 세션·어느 이벤트의 실행이었는지** 끝내 가리지 못했다
#   (대화 기록 4개 세션에 해당 시각 이벤트 없음). 훅은 stdin 으로 session_id·hook_event_name 을 받는데 읽지 않았다.
# 남기는 곳: ① 잠금 디렉터리의 info(다음 실행이 「죽은 잠금 회수」·「실행 중 건너뜀」 때 누구였는지 함께 기록)
#   ② 클론별 실행 일지 .git/dz-sync-runs.log — start/end 쌍(끝 줄이 없는 start = 중간에 죽은 실행). 최근 400줄만 둔다.
#   개인 sync-log.md 에는 이상(죽은 실행·건너뜀)만 남긴다 — 매 턴 두 줄씩 늘리면 여러 기기 로그가 불어난다.
HOOK_IN=""
if [ ! -t 0 ]; then IFS= read -r -t 1 -d '' HOOK_IN 2>/dev/null || true; fi
_hook_field() { printf '%s' "$HOOK_IN" | tr -d '\n' | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" | head -1; }
HOOK_SESSION="$(_hook_field session_id)"
HOOK_EVENT="$(_hook_field hook_event_name)"
RUN_WHO="모드 ${MODE} · 이벤트 ${HOOK_EVENT:-수동} · 세션 ${HOOK_SESSION:0:8}"
[ -n "$HOOK_SESSION" ] || RUN_WHO="모드 ${MODE} · 이벤트 ${HOOK_EVENT:-수동} · 세션 없음"
_runs_journal() {   # $1=start|end
  local gd j
  gd="$(git rev-parse --absolute-git-dir 2>/dev/null)" || return 0
  j="$gd/dz-sync-runs.log"
  printf '%s %s pid=%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$$" "$RUN_WHO" >> "$j" 2>/dev/null || return 0
  if [ "$1" = start ] && [ "$(wc -l < "$j" 2>/dev/null | tr -d ' ')" -gt 500 ] 2>/dev/null; then
    tail -400 "$j" > "$j.tmp" 2>/dev/null && mv "$j.tmp" "$j" 2>/dev/null
  fi
  return 0
}
_runlock_release() {
  if [ -n "$RUNLOCK_DIR" ]; then rm -rf "$RUNLOCK_DIR" 2>/dev/null; _runs_journal end; fi
  RUNLOCK_DIR=""
}
_runlock_take() {   # $1=잠금 경로 → 0=잡음
  mkdir "$1" 2>/dev/null || return 1
  printf '%s\n' "$$" > "$1/pid" 2>/dev/null
  date +%s > "$1/since" 2>/dev/null
  printf '%s · 시작 %s\n' "$RUN_WHO" "$(date '+%m-%d %H:%M:%S')" > "$1/info" 2>/dev/null
  RUNLOCK_DIR="$1"
  _runs_journal start
  trap '_runlock_release' EXIT
  trap '_runlock_release; exit 0' INT TERM HUP
  return 0
}
acquire_run_lock() {   # → 0=진행 1=다른 실행이 잡고 있음(건너뜀)
  [ "$RUNLOCK" = "1" ] || return 0
  [ "$DRYRUN" = "1" ] && return 0
  local gd lk pid since now age
  gd="$(git rev-parse --absolute-git-dir 2>/dev/null)" || return 0
  lk="$gd/dz-sync.run"
  _runlock_take "$lk" && return 0
  pid="$(cat "$lk/pid" 2>/dev/null || true)"
  BUSY_INFO="$(cat "$lk/info" 2>/dev/null || true)"
  since="$(cat "$lk/since" 2>/dev/null || true)"
  [ -n "$since" ] || since="$(stat -f %m "$lk" 2>/dev/null || stat -c %Y "$lk" 2>/dev/null || date +%s)"
  now="$(date +%s)"; age=$(( now - since ))
  # 막 만들어져 pid 를 아직 못 쓴 순간(10초 이내)은 살아 있는 것으로 본다
  if [ -z "$pid" ] && [ "$age" -lt 10 ]; then BUSY_PID="?"; return 1; fi
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ "$age" -lt "$RUNLOCK_MAX_AGE" ]; then
    BUSY_PID="$pid"; return 1
  fi
  # 죽은 잠금 회수 — 회수 직후 다른 실행이 먼저 잡았으면(mkdir 실패) 그쪽에 양보한다
  rm -rf "$lk" 2>/dev/null
  if _runlock_take "$lk"; then
    # 중간에 죽은 실행이 누구였는지 남긴다 — 「누가 받기를 끝냈나」를 다음 재발에서 가리기 위함 (v1.35.0)
    record "RUNLOCK 죽은 잠금 회수 (pid ${pid:-?} · ${age}s · 죽은 실행: ${BUSY_INFO:-정보 없음})"
    return 0
  fi
  BUSY_PID="$(cat "$lk/pid" 2>/dev/null || echo '?')"; BUSY_INFO="$(cat "$lk/info" 2>/dev/null || true)"; return 1
}
BUSY_PID=""; BUSY_INFO=""
if ! acquire_run_lock; then
  say "다른 동기화가 이 저장소에서 실행 중입니다(pid ${BUSY_PID}) — 이번 회차는 건너뜁니다(다음 턴에 다시 돕니다)"
  record "SKIP busy — 다른 동기화 실행 중 (pid ${BUSY_PID} · ${BUSY_INFO:-정보 없음}) · 이번: ${RUN_WHO}"
  exit 0
fi

# ---- 0.3 죽은(stale) 잠금 파일 자동 청소 (v1.17.0) ----
# 배경: 중단된 fetch/pull 이 `.git/refs/remotes/origin/main.lock` 같은 0바이트 잠금을 남기면
#       이후 모든 받기가 `unable to update local ref` 로 실패한다. 그런데 실패 사유가
#       "네트워크 등"으로 뭉뚱그려져 몇 시간 동안 원인이 가려졌다
#       (2026-07-23 허정명 연구원 실사고 — 미푸시 커밋 5건 누적. 진단: 참고자료/리포트/2026-07-23-dz-sync-죽은-ref-lock-진단.md).
# 안전 원칙 — 아래 **두 조건을 모두** 만족할 때만 제거한다:
#   ① 이 저장소에서 실행 중인 git 프로세스가 없다 (작업 중인 잠금을 뺏지 않는다)
#   ② 잠금 파일이 LOCK_MIN_AGE 초 이상 오래됐다 (막 생긴 정상 잠금 보호)
# 끄기: DZ_SYNC_LOCKCLEAN=0
clean_stale_locks() {
  [ "$LOCKCLEAN" = "1" ] || return 0
  [ "$DRYRUN" = "1" ] && return 0
  local gd locks n=0 f age now
  gd="$(git rev-parse --git-dir 2>/dev/null)" || return 0
  locks="$(find "$gd" \( -name '*.lock' \) -type f 2>/dev/null)"
  [ -n "$locks" ] || return 0
  # ① 실행 중 git 프로세스 확인 — 있으면 손대지 않는다
  if pgrep -f "git " >/dev/null 2>&1; then
    local mypid=$$
    # 자기 자신(이 훅이 부른 git)이 아닌 다른 git 이 도는지 대략 확인 — 있으면 보수적으로 skip
    if [ "$(pgrep -f 'git (fetch|pull|push|clone|rebase|merge|commit)' 2>/dev/null | grep -v "^${mypid}\$" | wc -l | tr -d ' ')" != "0" ]; then
      say "잠금 파일이 있으나 실행 중인 git 작업이 감지되어 건드리지 않습니다(정상 동작 보호)"
      return 0
    fi
  fi
  now="$(date +%s)"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    # ② 오래된 잠금만
    age=$(( now - $(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo "$now") ))
    [ "$age" -ge "$LOCK_MIN_AGE" ] || continue
    rm -f "$f" 2>/dev/null && { n=$((n+1)); record "stale lock removed (${age}s old): ${f#$PROJECT_DIR/}"; }
  done <<< "$locks"
  if [ "$n" -gt 0 ]; then
    say "🧹 죽은 잠금 파일 ${n}건 정리 — 중단된 이전 작업의 잔여물이라 받기를 막고 있었습니다"
  fi
}

# ---- 0.3.1 고착 상태에서도 잠금은 치운다 (v1.28.1, 2026-09-08 신설) ----
# 배경(실측 2026-09-08): 바로 아래 건강 게이트는 분리된 HEAD·중단된 rebase 를 만나면 곧바로 종료한다.
#   그래서 종전에는 본문 뒤쪽의 clean_stale_locks 호출에 **한 번도 도달하지 못했고**, 고착된 저장소에
#   죽은 잠금이 그대로 쌓였다. 유지수 대리 PC 에서 `.git/packed-refs.lock` 이 8일간 남아 매 git 작업에
#   `File exists` 오류를 뿜었다 — 커밋은 성공하는데 오류가 함께 나와 실패로 보이지 않았다
#   (진단: 참고자료/리포트/2026-09-04-forge-리베이스중단-미저장작업-복구-진단.md §2.2).
# ⛔ 게이트의 판단·순서·문구는 한 줄도 바꾸지 않는다 — 잠금만 치우고, 동기화는 여전히 하지 않는다.
#    (자동 복구 금지: 잔해는 고장이면서 동시에 안전장치다 — 2026-08-28 작업트리 롤백 실사고)
# ---- 0.3.2 계측 파이프라인 점검 (v1.28.1, 2026-09-08 신설) --------------------
# 왜 필요한가: forge 는 자기 가드를 걸려고 저장소 로컬 core.hooksPath 를 .githooks 로 잡는다.
#   그러면 Litmus(사내 AI 계측 도구)의 전역 훅 디렉토리가 **통째로 무시**되므로, forge 가
#   Litmus 훅을 대신 불러 준다. 그런데 그 대행이 4종 중 3종뿐이었고 post-merge 가 빠져 있었다.
#   빠진 사실을 **아무도 대조하지 않아 3개월 넘게 조용히 계측만 새어 나갔다**
#   (진단: 참고자료/리포트/2026-09-08-리트머스-산도미집계-훅대행-부분이식-원인진단.md §3.1).
# ⛔ 대행을 유지하는 한 Litmus 가 훅을 늘릴 때마다 따라가야 한다. 그 대조를 사람이 아니라
#    이 훅이 한다. Litmus 미설치·훅 경로 미독점 PC 에서는 조용히 지나간다.
_chk_stamp() { local gd; gd="$(git rev-parse --git-dir 2>/dev/null)" || return 1; printf '%s/dz-sync-check-%s' "$gd" "$1"; }
_throttled() {   # $1=키 → 0=지금 알려도 됨 (하루 한 번). 매 턴 같은 경고를 쏟지 않기 위함.
  local f now last
  f="$(_chk_stamp "$1")" || return 1
  now="$(date +%s)"; last=0; [ -f "$f" ] && last="$(cat "$f" 2>/dev/null || echo 0)"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge "$CHECK_GAP" ] || return 1
  printf '%s' "$now" > "$f" 2>/dev/null || true
  return 0
}
_litmus_hooks_dir() {
  local d="${DZ_SYNC_LITMUS_HOOKS:-$HOME/Library/Application Support/Litmus/git-hooks}"
  [ -d "$d" ] || return 1
  printf '%s' "$d"
}

# ⓐ 훅 대행 완전성 — Litmus 훅 목록과 .githooks 대행 목록을 대조한다
check_litmus_dispatch() {
  [ "$LITMUSCHK" = "1" ] || return 0
  local cur d h n missing=""
  cur="$(git config core.hooksPath 2>/dev/null || true)"
  [ "$cur" = ".githooks" ] || return 0          # 훅 경로를 독점하지 않으면 대행 의무가 없다
  d="$(_litmus_hooks_dir)" || return 0          # Litmus 미설치 PC 는 조용히
  for h in "$d"/*; do
    [ -f "$h" ] || continue
    n="$(basename "$h")"
    case "$n" in .*) continue ;; esac
    if [ ! -e "$PROJECT_DIR/.githooks/$n" ]; then missing="${missing} ${n}(없음)"; continue; fi
    grep -q "litmus-hook" "$PROJECT_DIR/.githooks/$n" 2>/dev/null || missing="${missing} ${n}(대행안함)"
  done
  [ -n "$missing" ] || return 0
  record "LITMUS 대행 누락:${missing}"
  _throttled "litmus-dispatch" || return 0
  say "⚠️ 계측 훅 대행이 빠졌습니다 —${missing}"
  say "   이 저장소는 core.hooksPath 로 훅 경로를 독점하므로, 대행하지 않는 훅은 아예 울리지 않습니다."
  say "   → 그 훅이 잡아야 할 커밋이 산도(AI 기여 비율) 집계에서 조용히 빠집니다. 관리자에게 알리세요."
  return 0
}

# ⓑ 놓친 커밋 — 리트머스가 스스로 「못 받았다」고 쌓아 둔 목록을 읽는다
# ⚠️ 타사 도구의 내부 상태 파일에 기대는 점검이다. 파일·형식이 바뀌면 조용히 건너뛴다(읽기 전용).
check_commit_gap() {
  [ "$LITMUSCHK" = "1" ] || return 0
  local sj n
  sj="${DZ_SYNC_LITMUS_STATE:-$HOME/Library/Application Support/Litmus/state.json}"
  [ -f "$sj" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  n="$(DZ_SJ="$sj" DZ_PD="$PROJECT_DIR" python3 -c '
import json, os, sys
try:
    d = json.load(open(os.environ["DZ_SJ"], encoding="utf-8"))
    p = os.environ["DZ_PD"].rstrip("/")
    print(sum(1 for x in d.get("commitGapPending", []) if str(x.get("repoPath", "")).rstrip("/") == p))
except Exception:
    print(0)
' 2>/dev/null)"
  case "${n:-}" in ''|*[!0-9]*) return 0 ;; esac
  [ "$n" -ge "$GAP_WARN" ] || return 0
  record "LITMUS 놓친 커밋 ${n}건 (임계 ${GAP_WARN})"
  _throttled "commit-gap" || return 0
  say "⚠️ 리트머스가 못 받은 커밋이 ${n}건 쌓여 있습니다 (임계 ${GAP_WARN}건)"
  say "   커밋은 있는데 계측에 안 들어간 상태입니다 — 그만큼 산도가 빠집니다."
  say "   → Litmus 앱에서 「놓친 커밋」을 확인·반영하세요. 계속 늘면 훅 배선을 의심합니다."
  return 0
}

clean_stale_locks
check_litmus_dispatch
check_commit_gap

BRANCH="$(git symbolic-ref --short HEAD 2>/dev/null || true)"
# 저장소 건강 게이트 (2026-08-07 신설) — 분리된 HEAD·중단된 rebase 는 동기화 전면 정지 상태다.
# 종전에는 한 줄만 남기고 조용히 넘어가 20시간 넘게 무동기인 것을 아무도 몰랐고,
# 그 사이 원격을 못 본 채 채번해 AI트렌드 번호가 두 항목에 갈렸다 (실사고 2026-08-07).
_rebase_left() {
  [ -e "$(git rev-parse --git-path rebase-merge 2>/dev/null)" ] ||
  [ -e "$(git rev-parse --git-path rebase-apply 2>/dev/null)" ]
}

# ---- 고착 상태에 「무엇이 몇 건 매달려 있는지」를 숫자로 알린다 (v1.28.1, 2026-09-08) ----
# 계기: 「분리된 HEAD 상태 — 건너뜀」이 비개발 직군에게 경고로 읽히지 않아 그대로 방치됐다.
#   실측 방치 시간 — 2026-09-04 유지수 대리 PC 17시간 30분(미저장 135줄) · 2026-09-04 22일(85파일)
#   · 2026-09-08 15시간 30분(커밋 9개). 셋 다 훅은 매 턴 정확히 알리고 있었다.
#   부족했던 것은 판정이 아니라 **문구**다 — 무엇이 걸려 있는지 숫자가 없으면 사람이 안 움직인다.
# ⛔ 상태를 고치려 들지 않는다. 읽기만 한다(자동 복구 금지 — 2026-08-28 작업트리 롤백 실사고).
_stall_detail() {
  local unc unp bn rmdir oh since now mins ago
  # ⚠️ grep -c 는 0건일 때 종료코드 1 이라 `|| echo 0` 이 겹쳐 「0\n0」 두 줄이 된다 (2026-09-08 실측)
  unc="$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
  rmdir="$(git rev-parse --git-path rebase-merge 2>/dev/null || true)"
  [ -n "$rmdir" ] && [ -d "$rmdir" ] || rmdir="$(git rev-parse --git-path rebase-apply 2>/dev/null || true)"
  [ -n "$rmdir" ] && [ -d "$rmdir" ] || rmdir=""
  bn="${BRANCH:-}"
  if [ -z "$bn" ] && [ -n "$rmdir" ] && [ -f "$rmdir/head-name" ]; then
    bn="$(sed 's#^refs/heads/##' "$rmdir/head-name" 2>/dev/null || true)"
  fi
  [ -n "$bn" ] || bn="main"
  # ---- 「원격에 아직 없는 내 커밋」 수 (v1.29.1, 2026-09-11 교정) ----
  # 종전에는 origin/<브랜치>..HEAD 로 셌다. 그런데 리베이스가 멈추면 HEAD 는 **원격 커밋(onto) 위**에
  # 앉아 있고 내 커밋은 아직 그 위로 옮겨지지 않아 orig-head 쪽에만 있다 → **늘 0 이 나왔다.**
  # 실사고(2026-09-11 맥미니B): 원격에 없는 커밋 2건(97줄)이 43시간 매달려 있는데 훅은 매 입력마다
  # 「미푸시 0건」이라 알렸다. 알아채게 하려고 넣은 숫자가 「걱정할 것 없음」으로 읽혔다.
  # 진단: 참고자료/리포트/2026-09-11-맥미니B-rebase중단-미푸시0오표시-진단.md
  oh=""
  [ -n "$rmdir" ] && [ -f "$rmdir/orig-head" ] && oh="$(cat "$rmdir/orig-head" 2>/dev/null || true)"
  if [ -n "$oh" ]; then
    # 멈춘 리베이스 — 내 작업의 원본은 orig-head 에 있다. HEAD 에 이미 옮겨진 사본은 세지 않는다(이중 계산 방지).
    unp="$(git rev-list --count "$oh" "^origin/${bn}" 2>/dev/null || echo '?')"
  elif git rev-parse -q --verify "refs/heads/${bn}" >/dev/null 2>&1; then
    # 리베이스 없는 분리된 HEAD — 내 작업이 HEAD 쪽에 있을 수도, 브랜치 끝에 있을 수도 있다. 합집합으로 센다.
    unp="$(git rev-list --count HEAD "refs/heads/${bn}" "^origin/${bn}" 2>/dev/null || echo '?')"
  else
    unp="$(git rev-list --count HEAD "^origin/${bn}" 2>/dev/null || echo '?')"
  fi
  ago=""
  if [ -n "$rmdir" ]; then
    since="$(stat -f %m "$rmdir" 2>/dev/null || stat -c %Y "$rmdir" 2>/dev/null || echo '')"
    now="$(date +%s)"
    if [ -n "$since" ]; then
      mins=$(( (now - since) / 60 ))
      if   [ "$mins" -ge 1440 ]; then ago="$((mins/1440))일 전부터"
      elif [ "$mins" -ge 60 ];   then ago="$((mins/60))시간 전부터"
      else ago="${mins}분 전부터"; fi
    fi
  fi
  # 「미푸시」라는 말은 「올리기만 하면 된다」로 읽힌다. 원격에 없다는 사실을 그대로 적는다.
  say "   매달린 것: 미커밋 ${unc}건 · 원격에 아직 없는 내 커밋 ${unp}건${ago:+ · ${ago} 멈춤}"
  record "STALL 미커밋 ${unc} · 원격미반영 ${unp}${ago:+ · ${ago}}"
}

# ---- A등급 고착 자동 복구 (v1.29.0, 2026-09-08 신설) --------------------------
# 계기: 「알리기만」이 실패했다는 실측 — 22일 · 17시간 30분 · 15시간 30분 방치.
#   셋 다 훅은 매 턴 정확히 알리고 있었다. 그런데 증상 인원이 기획·설계 직군이라
#   복구 절차(rebase --quit → switch → stash)를 밟기 어렵다. 알아채게 만든 것과
#   고칠 수 있게 만든 것은 다르다 (차민수 수석 지적 2026-09-08).
#
# ⛔ 그러나 전부 자동화하지 않는다. 2026-08-27 사고에서 잔해는 **고장이면서 동시에
#   안전장치**였다 — 죽은 pull 이 작업트리만 원격판으로 덮은 상태에서 잔해를 먼저
#   걷으면 다음 커밋이 자산화를 지운다. 그래서 **껍데기(A등급)만** 자동으로 치운다.
#
# A등급 판별 — 다섯 조건을 **모두** 만족해야 한다 (하나라도 애매하면 손대지 않는다):
#   ① rebase 잔해가 있다
#   ② git-rebase-todo 파일이 **없다**  ← 2026-08-20 이 확립한 핵심 신호.
#      ⚠️ 「비어 있다」가 아니라 「없다」여야 한다. 2026-08-28 위험 사례는
#         todo 가 **있는** 채 HEAD==orig-head 였다(첫 커밋 edit 정지 모양).
#   ③ orig-head 가 있고 HEAD 와 같다 → 리베이스가 한 발짝도 진행하지 않았다
#   ④ 작업트리가 깨끗하다 → 죽은 pull(작업트리만 원격판) 모양을 이중으로 배제
#   ⑤ head-name 의 브랜치가 실재하고 그 끝이 HEAD 와 같다 → switch 가 아무것도 옮기지 않는다
#
# 복구: 안전망 갈래 → rebase --quit → switch (⛔ --abort 를 쓰지 않는다. main 을
#   되돌려 멈춰 있던 커밋 접근을 잃을 수 있다 — 2026-09-08 복구 리포트 §5-3)
#   실측(2026-09-08): --quit 만으로는 **분리된 HEAD 가 그대로 남는다.** switch 가 필수다.
_rebase_dir() {
  local d
  d="$(git rev-parse --git-path rebase-merge 2>/dev/null || true)"
  [ -n "$d" ] && [ -d "$d" ] && { printf '%s' "$d"; return 0; }
  d="$(git rev-parse --git-path rebase-apply 2>/dev/null || true)"
  [ -n "$d" ] && [ -d "$d" ] && { printf '%s' "$d"; return 0; }
  return 1
}
AH_BRANCH=""   # A등급으로 판정됐을 때 복귀할 브랜치
_is_shell_remnant() {
  local d oh hn bn
  d="$(_rebase_dir)" || return 1                       # ①
  [ -f "$d/git-rebase-todo" ] && return 1              # ② 있으면 껍데기가 아니다
  oh="$d/orig-head"; [ -f "$oh" ] || return 1          # ③
  [ "$(git rev-parse HEAD 2>/dev/null)" = "$(cat "$oh" 2>/dev/null)" ] || return 1
  [ -z "$(git status --porcelain 2>/dev/null)" ] || return 1   # ④
  hn="$d/head-name"; [ -f "$hn" ] || return 1          # ⑤
  bn="$(sed 's#^refs/heads/##' "$hn" 2>/dev/null)"
  [ -n "$bn" ] || return 1
  git rev-parse --verify -q "refs/heads/$bn" >/dev/null 2>&1 || return 1
  [ "$(git rev-parse "refs/heads/$bn" 2>/dev/null)" = "$(git rev-parse HEAD 2>/dev/null)" ] || return 1
  AH_BRANCH="$bn"; return 0
}
autoheal_shell_remnant() {
  case "$AUTOHEAL" in a|A) : ;; *) return 1 ;; esac
  _is_shell_remnant || return 1
  local before bk
  before="$(git rev-parse HEAD)"
  bk="backup/autoheal-$(date +%Y%m%d-%H%M%S)"
  say "🩹 중단된 rebase 의 **껍데기 잔해**를 감지했습니다 (명령 목록 없음 · 진행분 0 · 작업트리 깨끗)"
  git branch "$bk" >/dev/null 2>&1 || { say "   안전망 갈래를 만들지 못해 자동 복구를 중단합니다"; record "AUTOHEAL abort: branch fail"; return 1; }
  say "   안전망 갈래 보관: $bk"
  git rebase --quit >/dev/null 2>&1 || { say "   rebase --quit 실패 — 원상 유지"; record "AUTOHEAL abort: quit fail"; return 1; }
  git switch -q "$AH_BRANCH" >/dev/null 2>&1 || { say "   브랜치 복귀 실패 — 원상 유지(수동 확인 필요)"; record "AUTOHEAL abort: switch fail"; return 1; }
  # 복구 후 불변식 검증 — 하나라도 어긋나면 사람을 부른다
  if [ "$(git rev-parse HEAD)" != "$before" ] || _rebase_left || [ -n "$(git status --porcelain)" ]; then
    say "   ⛔ 복구 후 상태가 예상과 다릅니다 — 동기화를 멈춥니다. 갈래 $bk 로 원복 가능"
    record "AUTOHEAL post-check FAIL (backup $bk)"
    return 1
  fi
  say "   ✅ 복구 완료 — 브랜치 $AH_BRANCH · 커밋 위치 그대로 · 잃은 작업 없음"
  say "   되돌리려면: git -C \"$PROJECT_DIR\" switch -d $bk"
  record "AUTOHEAL OK: shell remnant cleared → $AH_BRANCH (backup $bk)"
  BRANCH="$AH_BRANCH"
  return 0
}
# ---- A등급 둘째 모양 — 「착수 직후 죽은 받기」 (v1.35.0, 2026-11-27 신설) --------------
# 계기(실측 2026-11-27 A1 11:24:57): 받기가 원격 지점(onto)으로 옮겨 간 직후, 첫 커밋을 적용하기 전에 끝났다.
#   rebase-merge 에 명령 목록이 남아 있어(껍데기가 아님) 위 판별에 걸리지 않았고, 분리된 HEAD 로
#   4시간 40분 동기화가 멈췄다. 이 모양은 **내 커밋이 하나도 옮겨지지 않았고 작업트리도 HEAD 와 같아**
#   원래 브랜치로 돌아가기만 하면 받기 전 상태 그대로다.
# 판별 — 여섯 조건을 **모두** 만족해야 한다:
#   ① rebase-merge 잔해(대화형 백엔드)가 있다   ② HEAD == onto → 내 커밋이 하나도 옮겨지지 않았다
#   ③ stopped-sha 가 없다 → 충돌·edit 로 멈춘 것이 아니다   ④ 미해결 0 · 작업트리 깨끗 → 죽은 pull 의 「작업트리만 덮기」 배제
#   ⑤ head-name 의 브랜치가 실재하고 그 끝 == orig-head → 내 커밋은 전부 브랜치에 그대로 있다
#   ⑥ onto ≠ orig-head (같으면 위 껍데기 판별의 영역)
# ⛔ 2026-08-28 위험 사례(작업트리=원격판 · HEAD=내 커밋)는 ②·④ 에서 걸러진다.
# 복구: 안전망 갈래(HEAD) → rebase --quit(autostash 는 stash 목록에 보존됨) → switch <브랜치>
_is_dead_start() {
  local d bn
  d="$(git rev-parse --git-path rebase-merge 2>/dev/null || true)"
  [ -n "$d" ] && [ -d "$d" ] || return 1                                          # ①
  [ -f "$d/onto" ] && [ -f "$d/orig-head" ] && [ -f "$d/head-name" ] || return 1
  [ "$(git rev-parse HEAD 2>/dev/null)" = "$(cat "$d/onto" 2>/dev/null)" ] || return 1   # ②
  [ -e "$d/stopped-sha" ] && return 1                                              # ③
  [ -z "$(git ls-files -u 2>/dev/null)" ] || return 1                              # ④
  [ -z "$(git status --porcelain 2>/dev/null)" ] || return 1
  bn="$(sed 's#^refs/heads/##' "$d/head-name" 2>/dev/null)"; [ -n "$bn" ] || return 1
  git rev-parse --verify -q "refs/heads/$bn" >/dev/null 2>&1 || return 1          # ⑤
  [ "$(git rev-parse "refs/heads/$bn" 2>/dev/null)" = "$(cat "$d/orig-head" 2>/dev/null)" ] || return 1
  [ "$(cat "$d/onto" 2>/dev/null)" != "$(cat "$d/orig-head" 2>/dev/null)" ] || return 1  # ⑥
  AH_BRANCH="$bn"; return 0
}
autoheal_dead_start() {
  case "$AUTOHEAL" in a|A) : ;; *) return 1 ;; esac
  _is_dead_start || return 1
  local tip bk
  tip="$(git rev-parse "refs/heads/$AH_BRANCH")"
  bk="backup/autoheal-$(date +%Y%m%d-%H%M%S)"
  say "🩹 **착수 직후 죽은 받기**를 감지했습니다 (내 커밋 0건 옮겨짐 · 정지 커밋 없음 · 작업트리 깨끗)"
  git branch "$bk" HEAD >/dev/null 2>&1 || { say "   안전망 갈래를 만들지 못해 자동 복구를 중단합니다"; record "AUTOHEAL(dead-start) abort: branch fail"; return 1; }
  git rebase --quit >/dev/null 2>&1 || { say "   rebase --quit 실패 — 원상 유지"; record "AUTOHEAL(dead-start) abort: quit fail"; return 1; }
  git switch -q "$AH_BRANCH" >/dev/null 2>&1 || { say "   브랜치 복귀 실패 — 원상 유지(수동 확인 필요)"; record "AUTOHEAL(dead-start) abort: switch fail"; return 1; }
  if [ "$(git rev-parse HEAD)" != "$tip" ] || _rebase_left || [ -n "$(git status --porcelain)" ]; then
    say "   ⛔ 복구 후 상태가 예상과 다릅니다 — 동기화를 멈춥니다. 갈래 $bk 로 원복 가능"
    record "AUTOHEAL(dead-start) post-check FAIL (backup $bk)"
    return 1
  fi
  say "   ✅ 복구 완료 — 브랜치 $AH_BRANCH 로 복귀 · 내 커밋 그대로 · 받기는 이어서 다시 합니다"
  record "AUTOHEAL OK: dead-start rebase cleared → $AH_BRANCH (backup $bk)"
  BRANCH="$AH_BRANCH"
  return 0
}
if _rebase_left; then autoheal_shell_remnant || autoheal_dead_start || true; fi

if [ -z "$BRANCH" ]; then
  _reb="없음"; _rebase_left && _reb="있음(중단된 rebase)"
  say "⛔ 분리된 HEAD — 동기화가 멈춰 있습니다. 받기·보내기 모두 안 됩니다. (rebase 잔해: ${_reb})"
  _stall_detail
  say "   이 상태에서는 원격을 볼 수 없어 AI트렌드 채번 등 공용 자산화가 반드시 충돌합니다."
  say "   ⛔ 복구 전까지 공용 자산화·채번을 보류하세요 — 절차: 규칙/프로세스/Forge-GitLab-운영가이드.md §6.4"
  record "SKIP detached-HEAD (rebase 잔해 ${_reb}) — 동기화 정지 상태, 사용자 고지함"
  fail_streak_bump "분리된 HEAD"
  exit 0
fi
if _rebase_left; then
  say "⛔ 중단된 rebase 잔해 감지 — 작업트리가 중간 상태입니다 (동기화 건너뜀)."
  _stall_detail
  say "   ⛔ 공용 자산화·채번을 보류하고 복구하세요 — 절차: 규칙/프로세스/Forge-GitLab-운영가이드.md §6.4"
  record "SKIP rebase-in-progress — 동기화 정지 상태, 사용자 고지함"
  fail_streak_bump "중단된 rebase 잔해"
  exit 0
fi
# 중단된 병합 잔해 (v1.34.0) — 병합 받기(아래 _pull_once)가 중간에 죽으면 MERGE_HEAD 가 남는다.
# ⛔ 여기서 멈추지 않으면 바로 뒤의 미해결 자동 복구(rc.24 — 로컬 판 채택)가 병합 충돌을 「autostash 충돌」로
#    오인해 원격 쪽 변경을 버린 채 닫는다. 잔해는 사람이 본다.
_merge_left() { [ -e "$(git rev-parse --git-path MERGE_HEAD 2>/dev/null)" ]; }
if _merge_left; then
  say "⛔ 중단된 병합 잔해 감지(MERGE_HEAD) — 작업트리가 중간 상태입니다 (동기화 건너뜀)."
  _stall_detail
  say "   ⛔ 공용 자산화·채번을 보류하고 복구하세요 — 절차: 규칙/프로세스/Forge-GitLab-운영가이드.md §6.4"
  record "SKIP merge-in-progress — 동기화 정지 상태, 사용자 고지함"
  fail_streak_bump "중단된 병합 잔해"
  exit 0
fi

WHO="$(git config user.name 2>/dev/null || echo '사용자')"
TS="$(date '+%Y-%m-%d %H:%M')"

# git 네트워크 명령 공통 옵션 (연결 후 전송이 저속으로 정체하면 중단)
GIT_NET=(-c http.lowSpeedLimit=1000 -c "http.lowSpeedTime=${GIT_LOWSPEED_TIME}")

# ---- 원격 도달성 선점검 — 망 밖에서 세션 시작이 길게 멈추는 것 방지 → 0=도달 1=불가 ----
# origin 프로토콜(http/https)을 그대로 따라 점검한다 (http origin을 https로 시도하면 SSL 핸드셰이크 실패로 오판).
remote_reachable() {
  command -v curl >/dev/null 2>&1 || return 0   # curl 없으면 점검 생략(git에 위임)
  local scheme host
  case "$ORIGIN" in
    https://*) scheme=https ;;
    http://*)  scheme=http  ;;
    *)         return 0 ;;   # SSH 등 비-HTTP origin은 점검 생략(git에 위임)
  esac
  host=$(printf '%s' "$ORIGIN" | sed -E 's#^https?://([^/]+)/.*#\1#')
  host="${host##*@}"   # user:pass@ 자격정보 제거
  curl -ksS -o /dev/null --connect-timeout "$CONNECT_TIMEOUT" --max-time "$((CONNECT_TIMEOUT + 5))" "${scheme}://$host" >/dev/null 2>&1
}

# ---- 0.4 git 오류 사유 분류 (v1.17.0) ----
# "네트워크 등" 뭉뚱그림 대신 실제 원인을 구분해 보고한다(원인 오인이 지연의 직접 원인이었다).
# 사용: classify_git_error "<git stderr 내용>" → 전역 ERR_KIND / ERR_HINT 설정
classify_git_error() {
  local e="$1"
  case "$e" in
    *"cannot lock ref"*|*"unable to update local ref"*|*"Unable to create"*".lock"*|*"index.lock"*)
      ERR_KIND="잠금(ref lock)"
      ERR_HINT="중단된 이전 git 작업이 남긴 잠금 때문입니다. 다음 실행에서 자동 청소되며, 급하면 관리자에게 문의하세요." ;;
    *"Could not resolve host"*|*"Failed to connect"*|*"Connection refused"*|*"Operation timed out"*|*"unable to access"*)
      ERR_KIND="망 미도달"
      ERR_HINT="사내망(VPN) 연결을 확인하세요. 로컬 작업은 보존되며 연결되면 자동 재시도됩니다." ;;
    *"Authentication failed"*|*"could not read Username"*|*"403"*|*"Permission denied"*)
      ERR_KIND="인증 실패"
      ERR_HINT="GitLab 자격증명이 만료·변경됐을 수 있습니다. 다음 push 때 재입력하거나 관리자에게 문의하세요." ;;
    *CONFLICT*|*"Merge conflict"*|*"needs merge"*|*"unmerged files"*)
      ERR_KIND="병합 충돌"
      ERR_HINT="자동 병합 대상이 아닌 충돌입니다(안전 정책). 백업 브랜치를 확인하고 관리자에게 문의하세요." ;;
    *"shallow"*|*"unshallow"*)
      ERR_KIND="얕은 클론 관련"
      ERR_HINT="얕은 클론(--depth 1) 상태의 이력 범위 문제일 수 있습니다. 'git fetch --unshallow' 1회로 전체 전환 가능합니다." ;;
    *) ERR_KIND="원인 미상"
       ERR_HINT="아래 원문을 관리자에게 전달하면 원인 파악이 빨라집니다." ;;
  esac
}

# ---- 0.6 미푸시 누적 경고 (v1.17.0) ----
# 조용한 실패가 여러 사이클 이어지면 로컬 커밋만 쌓인다. 매 턴 1줄 로그는 눈에 안 들어오므로
# 누적이 임계치를 넘으면 눈에 띄게 경고한다(2026-07-23 실사고에서 5건 쌓일 때까지 몇 시간 미인지).
warn_unpushed() {
  local ahead
  ahead="$(git rev-list --count "origin/$BRANCH..HEAD" 2>/dev/null || echo 0)"
  [ "$ahead" -ge "$AHEAD_WARN" ] 2>/dev/null || return 0
  say "🚨 원격에 올리지 못한 커밋이 ${ahead}건 쌓였습니다 — 동기화가 반복 실패 중일 수 있습니다"
  say "   확인: git status · git log origin/$BRANCH..HEAD --oneline · 로그 _개인/sync-log.md"
  record "UNPUSHED backlog: ${ahead} commits (>= ${AHEAD_WARN})"
}

# ---- 0.45 누적 기록 자동 병합 (v1.37.0, 2026-12-30 신설 — 차민수 수석 승인) ----
# 계기: 여러 세션이 history/_timeline.md 끝에 줄을 붙여 매번 충돌했고(9월 이후 실제 병합 재현 — 타임라인 충돌 29개 중
#   26개가 「양쪽 추가만」), 임시보관 복원 충돌에서는 자동 복구가 한쪽 판을 버려 줄이 실제로 사라졌다(2026-12-24 A1).
#   진단: 워크스페이스 참고자료/리포트/2026-12-30-forge-동기화충돌-점검-자동병합-방안.md
# 대상: history/_timeline.md 만. 조건: 충돌 덩어리마다 「양쪽 다 추가만」(공통 조상 구간이 비어 있음).
# 하나라도 벗어나면 1 을 돌려주고 아무것도 바꾸지 않는다 → 호출부는 종전대로 멈춘다.
AUTOMERGE="${DZ_SYNC_AUTOMERGE:-1}"
AM_WHY=""
_am_allowed() { case "$1" in */history/_timeline.md) return 0 ;; *) return 1 ;; esac; }

# ---- 한쪽이 지운 기존 줄 되살리기 (v1.38.0, 2026-12-30 신설 — 차민수 수석 승인) ----
# 계기(실사고 2026-12-24): A1 이 타임라인 기존 줄을 지운 채 올렸고 맥미니B 는 같은 자리에 줄을 더해, v1.37.0 조건
#   (양쪽 추가만)에 걸리지 않아 6일간 멈췄다. 타임라인은 쌓기만 하는 기록이라 사라진 줄은 사고로 보고 되살린다.
# 고쳐 쓴 줄은 옛 줄·새 줄이 함께 남으면 안 되므로 멈춘다. 「고쳐 쓴 줄」 = 지운 쪽이 새로 쓴 줄 중에
#   ① 앞뒤로 같은 글자가 긴 쪽의 절반 이상 이거나 ② 낱말 절반 이상이 겹치는 줄이 있음. 그 밖은 지운 줄로 본다.
# ⛔ LC_ALL=C(바이트 단위)로 부른다 — awk 종류(macOS·gawk)와 로케일에 따라 결과가 갈리지 않게.
_TL_AWK='
function sim(a,b,  la,lb,i,m,n,x,y,A,W,na,nb,c){
  a=substr(a,1,600);b=substr(b,1,600);la=length(a);lb=length(b);m=la<lb?la:lb;n=la>lb?la:lb
  if(!n)return 1
  for(i=1;i<=m&&substr(a,i,1)==substr(b,i,1);i++);
  x=i-1
  for(y=0;y<m-x&&substr(a,la-y,1)==substr(b,lb-y,1);y++);
  if((x+y)*2>=n)return 1
  na=split(a,A,/[ \t]+/);for(i=1;i<=na;i++)W[A[i]]++
  nb=split(b,A,/[ \t]+/);c=0;for(i=1;i<=nb;i++)if(W[A[i]]>0){W[A[i]]--;c++}
  return c*4>=na+nb }
function minor(l){return l~/^[ \t]*$/||l~/^[ \t]*<!--.*-->[ \t]*$/}   # 빈 줄·표식 주석은 판정하지 않는다
'
# $1=조상 $2=나중 판 $3=다른 파일에 새로 생긴 줄(옮긴 줄 판별용, 빈 파일 가능) → 지워진 줄만 출력(고친 줄·옮긴 줄 제외)
_tl_lost() {
  LC_ALL=C awk "$_TL_AWK"'
  BEGIN{
    while((getline l<ARGV[1])>0){B[l]++;L[++n]=l}
    while((getline l<ARGV[2])>0){S[l]++;if(S[l]>B[l]+0&&!minor(l))N[++k]=l}
    while((getline l<ARGV[3])>0)P[l]++
    for(j=1;j<=n;j++){l=L[j];if(minor(l)||++T[l]<=S[l]+0||P[l]>0)continue
      e=0;for(i=1;i<=k;i++)if(sim(l,N[i])){e=1;break}
      if(!e)print l}
  }' "$1" "$2" "$3"
}
# diff3 결과로 합본을 만든다. $1=diff3 $2=조상 $3=원격 $4=내것 $5=되살린 줄 목록(출력) → 합본은 표준출력
#   0=합침 · 3=양쪽 다 기존 줄을 바꿈 · 4=고쳐 쓴 줄 · 5=자리를 옮긴 줄
_tl_revive() {
  LC_ALL=C awk -v out="$5" "$_TL_AWK"'
  function die(c){rc=c;exit c}
  function keeps(s,  i,j){j=1;for(i=1;i<=C[s]&&j<=C[1];i++)if(H[s,i]==H[1,j])j++;return j>C[1]}
  function flush(  k,d,i,j,l,U,K,G,g,a,b,t){
    if(!C[1]){                                    # 양쪽 추가만 — 앞뒤로 똑같은 줄은 한 번만
      for(a=0;a<C[0]&&a<C[2]&&H[0,a+1]==H[2,a+1];a++);
      for(b=0;b<C[0]-a&&b<C[2]-a&&H[0,C[0]-b]==H[2,C[2]-b];b++);
      for(i=1;i<=C[0]-b;i++)print H[0,i]
      for(i=a+1;i<=C[2];i++)print H[2,i]
      return }
    if(keeps(2)){k=2;d=0}else if(keeps(0)){k=0;d=2}else die(3)
    for(i=1;i<=C[d];i++)U[H[d,i]]++
    for(i=1;i<=C[k];i++)K[H[k,i]]++
    for(i=1;i<=C[1];i++){l=H[1,i];if(U[l]>0){U[l]--;G[l]++;continue}
      if(minor(l))continue
      if(F[d,l]>=F[1,l])die(5)
      for(j=1;j<=NN[d];j++)if(sim(l,N[d,j]))die(4)
      print l > out }
    if(k==0)for(i=1;i<=C[0];i++)print H[0,i]
    for(i=1;i<=C[d];i++){l=H[d,i];if(G[l]>0){G[l]--;continue};if(!minor(l)&&K[l]>0)continue;print l}
    if(k==2)for(i=1;i<=C[2];i++)print H[2,i] }
  BEGIN{
    while((getline l<ARGV[2])>0)F[1,l]++
    while((getline l<ARGV[3])>0)if(++F[0,l]>F[1,l]+0&&!minor(l))N[0,++NN[0]]=l
    while((getline l<ARGV[4])>0)if(++F[2,l]>F[1,l]+0&&!minor(l))N[2,++NN[2]]=l
    printf "" > out; st=-1
    while((getline l<ARGV[1])>0){
      if(l~/^<<<<<<< /){st=0;C[0]=C[1]=C[2]=0}
      else if(st==0&&l~/^\|\|\|\|\|\|\| /)st=1
      else if(st==1&&l=="=======")st=2
      else if(st==2&&l~/^>>>>>>> /){flush();st=-1}
      else if(st>=0)H[st,++C[st]]=l
      else print l }
    exit 0 }' "$1" "$2" "$3" "$4"
}
_am_union() {   # $1=조상 $2=원격 $3=내것 $4=결과 → 0=안전하게 합침
  local d f; d="$(mktemp -d "${TMPDIR:-/tmp}/dz-am.XXXXXX")" || return 1
  for f in 1 2 3; do
    eval "cp \"\$$f\" \"$d/$f\"" || { rm -rf "$d"; return 1; }
    [ -s "$d/$f" ] || { AM_WHY="빈 파일"; rm -rf "$d"; return 1; }
    [ -z "$(tail -c1 "$d/$f")" ] || echo >> "$d/$f"      # 끝 줄바꿈이 없으면 두 줄이 붙는다
    if LC_ALL=C grep -qE '^(<<<<<<<|>>>>>>>|[|]{7})( |$)|^=======$' "$d/$f"; then AM_WHY="본문에 충돌 표식"; rm -rf "$d"; return 1; fi
    LC_ALL=C sort "$d/$f" > "$d/$f.s"
  done
  git merge-file -p --diff3 "$d/2" "$d/1" "$d/3" > "$d/m" 2>/dev/null
  [ $? -le 127 ] || { AM_WHY="병합 계산 실패"; rm -rf "$d"; return 1; }
  if ! LC_ALL=C awk '/^\|\|\|\|\|\|\| /{b=1;next} b&&/^=======$/{b=0;next} b{bad=1;exit} END{exit bad}' "$d/m"; then
    # 기존 줄이 걸린 충돌 (v1.38.0) — 한쪽이 지우기만 했으면 되살려 합친다
    _tl_revive "$d/m" "$d/1" "$d/2" "$d/3" "$d/rev" > "$d/r"
    case $? in
      0) ;;
      3) AM_WHY="같은 줄을 양쪽이 고침"; rm -rf "$d"; return 1 ;;
      4) AM_WHY="한쪽이 기존 줄을 고쳐 씀"; rm -rf "$d"; return 1 ;;
      5) AM_WHY="한쪽이 기존 줄을 다른 자리로 옮김"; rm -rf "$d"; return 1 ;;
      *) AM_WHY="되살리기 계산 실패"; rm -rf "$d"; return 1 ;;
    esac
    LC_ALL=C sort "$d/rev" > "$d/rev.s"; LC_ALL=C sort "$d/r" > "$d/r.s"
    if [ -n "$(LC_ALL=C comm -23 "$d/rev.s" "$d/r.s")" ]; then AM_WHY="검산 실패(되살린 줄 누락)"; rm -rf "$d"; return 1; fi
  else
    : > "$d/rev"
    git merge-file -p --union "$d/2" "$d/1" "$d/3" > "$d/r" 2>/dev/null
  fi
  LC_ALL=C sort "$d/r" > "$d/r.s"
  # 검산 ① 양쪽이 새로 쓴 줄이 전부 남았는가 ② 아무도 지우지 않은 줄이 사라지지 않았는가
  # ⛔ 이 반복문을 파이프에 물리지 않는다 — 하위 셸에서 돌아 return 이 함수를 끝내지 못한다(배포 전 검토에서 발견)
  : > "$d/del.u"
  for f in 2 3; do
    LC_ALL=C comm -13 "$d/1.s" "$d/$f.s" > "$d/add"
    LC_ALL=C comm -23 "$d/add" "$d/r.s" > "$d/lost"
    if [ -s "$d/lost" ]; then AM_WHY="검산 실패(추가 줄 누락)"; rm -rf "$d"; return 1; fi
    LC_ALL=C comm -23 "$d/1.s" "$d/$f.s" >> "$d/del.u"
  done
  LC_ALL=C sort "$d/del.u" > "$d/del"
  LC_ALL=C comm -23 "$d/1.s" "$d/r.s" > "$d/gone"
  LC_ALL=C comm -23 "$d/gone" "$d/del" > "$d/lost"
  if [ -s "$d/lost" ]; then AM_WHY="검산 실패(기존 줄 소실)"; rm -rf "$d"; return 1; fi
  cp "$d/r" "$4" && cp "$d/rev" "$4.되살림"; local rc=$?; rm -rf "$d"; return $rc
}
_am_report_revived() {   # $1=파일 $2=되살린 줄 목록 — 일부러 지운 줄이었으면 다시 지울 수 있게 화면·로그에 남긴다
  local c l
  [ -s "$2" ] || return 0
  c=$(wc -l < "$2" | tr -d ' ')
  say "   ♻️ $1 — 한쪽에서 지워진 기존 줄 ${c}개를 되살렸습니다 (일부러 지운 줄이면 다시 지우세요)"
  record "AUTOMERGE 되살림 ${c}줄 — $1"
  while IFS= read -r l; do record "    ♻️ $l"; done < "$2"
  sed -n '1,3p' "$2" | while IFS= read -r l; do echo "       ${l:0:100}"; done
}
auto_merge_append_only() {   # 0=합치고 main 을 옮김 · 1=손대지 않음
  [ "$AUTOMERGE" = 1 ] && [ "$DRYRUN" != 1 ] || { AM_WHY="꺼짐"; return 1; }
  [ -z "$(git status --porcelain 2>/dev/null)" ] || { AM_WHY="저장 안 된 변경 있음 — 응답 뒤 회차에서 다시 시도"; return 1; }
  local up="refs/remotes/origin/$BRANCH" d T rc n=0 f mode sha st c
  d="$(mktemp -d "${TMPDIR:-/tmp}/dz-amt.XXXXXX")" || return 1
  git merge-tree --write-tree --no-messages -z "$up" HEAD > "$d/out" 2>/dev/null; rc=$?
  [ $rc -eq 1 ] || { AM_WHY="병합 계산 불가(git 2.38 미만이거나 충돌 없음, rc=$rc)"; rm -rf "$d"; return 1; }
  exec 9< "$d/out"; IFS= read -r -d '' T <&9
  GIT_INDEX_FILE="$d/idx" git read-tree "$T" || { exec 9<&-; rm -rf "$d"; return 1; }
  : > "$d/files"
  while IFS= read -r -d '' f <&9; do
    [ -n "$f" ] || continue
    st="${f%%	*}"; mode="${st%% *}"; sha="${st#* }"; st="${sha#* }"; sha="${sha%% *}"; f="${f#*	}"
    _am_allowed "$f" || { AM_WHY="자동 대상 아님: $f"; exec 9<&-; rm -rf "$d"; return 1; }
    [ "$mode" = 100644 ] || { AM_WHY="일반 파일 아님: $f"; exec 9<&-; rm -rf "$d"; return 1; }
    grep -Fxq -- "$f" "$d/files" || printf '%s\n' "$f" >> "$d/files"
    c=$(grep -Fnx -- "$f" "$d/files" | cut -d: -f1)
    git cat-file blob "$sha" > "$d/$c.$st"
  done
  exec 9<&-
  while IFS= read -r f; do
    n=$((n+1))
    [ -f "$d/$n.1" ] && [ -f "$d/$n.2" ] && [ -f "$d/$n.3" ] || { AM_WHY="한쪽에서 삭제·신규: $f"; rm -rf "$d"; return 1; }
    _am_union "$d/$n.1" "$d/$n.2" "$d/$n.3" "$d/$n.r" || { AM_WHY="$AM_WHY: $f"; rm -rf "$d"; return 1; }
    sha="$(git hash-object -w "$d/$n.r")" || { rm -rf "$d"; return 1; }
    GIT_INDEX_FILE="$d/idx" git update-index --cacheinfo "100644,$sha,$f" || { rm -rf "$d"; return 1; }
  done < "$d/files"
  [ $n -gt 0 ] || { AM_WHY="충돌 파일 목록 없음"; rm -rf "$d"; return 1; }
  T="$(GIT_INDEX_FILE="$d/idx" git write-tree)" &&
  c="$(git commit-tree "$T" -p HEAD -p "$up" -m "chore(sync): $WHO $TS 누적 기록 자동 병합 ${n}개 파일")" &&
  git merge --ff-only -q "$c" >/dev/null 2>&1 || { AM_WHY="병합 커밋 적용 실패"; rm -rf "$d"; return 1; }
  say "🔀 누적 기록 ${n}개 파일을 양쪽 줄 모두 살려 자동 병합했습니다"; sed 's/^/     - /' "$d/files"
  n=0; while IFS= read -r f; do n=$((n+1)); _am_report_revived "$f" "$d/$n.r.되살림"; done < "$d/files"
  record "AUTOMERGE OK ${n} files → $(git rev-parse --short HEAD)"
  rm -rf "$d"; return 0
}

# ---- 0.5 미해결(unmerged) 충돌 자동 복구 (rc.24 / v1.12.4) ----
# autostash(자동 임시보관) 복원 충돌 등으로 미해결 파일이 남으면 git 이 pull 자체를 거부해
# 자동 동기화가 전면 중단된다 (2026-07-09 실사고 — 포지교육 회의록 파일명 변경+수정 중 pull).
# 복구 정책 (데이터 무유실):
#   1) 충돌 파일의 세 판(마커 포함 현재본·원격 판·로컬 판)을 전부 _개인/sync-conflict-백업/ 에 보관
#   2) "로컬 작업 판" 채택으로 자가 해소 — 원격 판은 git 이력에 그대로 있어 언제든 복원 가능,
#      로컬 판은 커밋 전이라 여기서 버리면 영구 유실되므로 로컬 우선이 안전하다
#   3) 사용자에게 백업 위치·검토 필요를 안내하고 sync-log 에 기록
# 끄기: DZ_SYNC_AUTORESOLVE=0 (안내만 하고 멈춤 — 기존 동작)
auto_recover_unmerged() {
  local files
  # core.quotePath=false 필수 — 기본값이면 한글 경로가 8진수 이스케이프+따옴표로 나와 파일명이 빗나간다
  files="$(git -c core.quotePath=false diff --name-only --diff-filter=U 2>/dev/null)"
  [ -n "$files" ] || return 0
  if [ "$AUTORESOLVE" != "1" ]; then
    say "⚠️ 미해결(unmerged) 충돌 파일이 있어 동기화가 막혀 있습니다 (자동 복구 꺼짐 DZ_SYNC_AUTORESOLVE=0):"
    printf '%s\n' "$files" | while IFS= read -r f; do [ -n "$f" ] && echo "    - $f"; done
    say "👉 파일 내 충돌 마커를 해소하고 git add 후 다시 동기화하거나, 관리자에게 문의하세요."
    record "UNMERGED present (autoresolve off) → manual fix needed"
    return 1
  fi
  if [ "$DRYRUN" = "1" ]; then
    echo "    (dryrun) 자동 복구 대상: $(printf '%s' "$files" | tr '\n' ' ')"
    return 0
  fi
  local ts bk side n=0 f safe
  ts="$(date +%Y%m%d-%H%M%S)"
  bk="$PROJECT_DIR/_개인/sync-conflict-백업/$ts"
  mkdir -p "$bk" 2>/dev/null || bk="${TMPDIR:-/tmp}/dz-sync-conflict-$ts" && mkdir -p "$bk" 2>/dev/null
  # 판 선택: 병합(merge) 중이면 ours=로컬 브랜치 작업 / 그 외(autostash 복원 등)는 theirs=임시보관된 로컬 작업
  if [ -f "$(git rev-parse --git-path MERGE_HEAD 2>/dev/null)" ]; then side="--ours"; else side="--theirs"; fi
  say "⚠️ 미해결 충돌 감지 → 자동 복구 시작 (로컬 작업 판 채택, 양측 백업: $bk)"
  printf '%s\n' "$files" > "$bk/충돌파일목록.txt" 2>/dev/null || true
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    safe="$(printf '%s' "$f" | tr '/' '_')"
    [ -f "$f" ] && cp "$f" "$bk/${safe}.충돌마커본" 2>/dev/null
    git show ":2:$f" > "$bk/${safe}.ours본" 2>/dev/null || true
    git show ":3:$f" > "$bk/${safe}.theirs본" 2>/dev/null || true
    AM_WHY=""
    if _am_allowed "$f" && [ "$AUTOMERGE" = 1 ] && git show ":1:$f" > "$bk/${safe}.조상본" 2>/dev/null \
       && _am_union "$bk/${safe}.조상본" "$bk/${safe}.ours본" "$bk/${safe}.theirs본" "$bk/${safe}.합본"; then
      cp "$bk/${safe}.합본" "$f" && git add -- "$f" 2>/dev/null
      say "  🔀 $f — 양쪽 줄을 모두 살려 합쳤습니다"; record "AUTO-RECOVER 합침 — $f"
      _am_report_revived "$f" "$bk/${safe}.합본.되살림"
      n=$((n+1)); continue
    fi
    # 타임라인은 합치지 못해도 한쪽 판을 버리지 않는다 (v1.38.0) — 2026-12-24 A1 에서 여기서 버린 줄이 그대로 원격까지 지워졌다
    if _am_allowed "$f"; then
      [ "$AUTOMERGE" = 1 ] || AM_WHY="자동 병합 꺼짐"
      say "  ⛔ $f — 자동으로 합칠 수 없어 그대로 둡니다 (${AM_WHY:-한쪽에 파일이 없음})"
      say "     파일의 충돌 표식을 정리해 양쪽 줄을 살린 뒤 git add 하세요. 두 판: $bk"
      record "AUTO-RECOVER 보류(버리지 않음) — $f (${AM_WHY:-한쪽에 파일이 없음})"
      n=$((n+1)); continue
    fi
    # 무엇을 버렸는지 눈에 보이게 남긴다 (2026-08-07 신설) — 백업만으로는 조용한 소실을 알 수 없다
    _ol=$(wc -l < "$bk/${safe}.ours본" 2>/dev/null | tr -d ' '); _tl=$(wc -l < "$bk/${safe}.theirs본" 2>/dev/null | tr -d ' ')
    if [ "$side" = "--ours" ]; then _keep="ours(${_ol:-0}행)"; _drop="theirs(${_tl:-0}행)"; else _keep="theirs(${_tl:-0}행)"; _drop="ours(${_ol:-0}행)"; fi
    printf '%s\t채택 %s\t버림 %s\n' "$f" "$_keep" "$_drop" >> "$bk/버린판-요약.txt" 2>/dev/null || true
    case "$f" in
      *AI트렌드/INDEX.md|*_current.md|*sync-log.md|*_index.md|*INDEX.md)
        say "  ⚠️ $f 는 누적 기록입니다 — 버린 ${_drop} 에 다른 사람 작업이 들어 있을 수 있습니다."
        say "     한쪽 판 채택으로 끝내지 말고 백업과 대조해 양쪽을 합치세요 (Forge-GitLab-운영가이드 §6.5)."
        record "AUTO-RECOVER 누적기록 주의 — $f 채택 ${_keep} / 버림 ${_drop}" ;;
    esac
    if git checkout "$side" -- "$f" 2>/dev/null; then
      git add -- "$f" 2>/dev/null
    else
      # 채택할 판에 파일이 없음(한쪽 삭제 충돌) → 삭제로 해소 (내용은 백업에 보존됨)
      git rm -q -- "$f" 2>/dev/null || git rm -q --cached -- "$f" 2>/dev/null || true
      say "  · $f — 채택 판에 없는 파일(삭제 충돌) → 삭제로 해소 (백업 보존)"
    fi
    n=$((n+1))
  done <<EOF_FILES
$files
EOF_FILES
  # 복구 성공 자가 검증 — 미해결이 남았으면 성공으로 보고하지 않는다 (정직한 실패)
  if [ -n "$(git ls-files -u 2>/dev/null)" ]; then
    say "⚠️ 자동 복구 미완 — 일부 충돌이 남아 수동 해소가 필요합니다 (백업: $bk)"
    record "AUTO-RECOVER incomplete (${n} tried) → manual fix needed, backup $bk"
    return 1
  fi
  [ -s "$bk/버린판-요약.txt" ] && say "   버린 판 요약: $bk/버린판-요약.txt (파일별 채택·버림 판과 줄 수)"
  say "✅ 자동 복구 ${n}건 완료 — 원격 판이 필요하면 백업($bk) 또는 git 이력에서 확인하세요"
  say "   ⛔ 병합·복구 뒤에는 「삭제줄 전수 검사」를 하세요 — 충돌로 안 걸리는 조용한 되돌림이 있습니다 (§6.5)"
  record "AUTO-RECOVER ${n} files ($side 채택) → backup $bk"
  return 0
}

# ---- 1. 로컬 변경 자동 커밋 (sync 모드) ----
# 흐름: git add -A → .githooks/pre-commit 사전 점검 → 차단 파일은 격리(unstage)하고 사용자 보고 → 나머지로 커밋
commit_local() {
  if [ -z "$(git status --porcelain)" ]; then
    say "로컬 변경 없음 — 커밋 생략"
    return 0
  fi
  # v1.19.0 신원 게이트 — git 신원 미설정(익명) 세션의 자동 커밋·올리기 차단.
  # 배경: 2026-07-28 실사고 — 커미터 '사용자'(신원 미설정) 세션이 공용 자산 98KB를 0바이트로 커밋.
  # 정상 신원은 dz-personal-init 이 정착하는 Amaranth 10 ID(예: [UC]차민수) — '[' 로 시작.
  if [ "${DZ_SYNC_ALLOW_ANON:-0}" != "1" ]; then
    case "$WHO" in
      "["*) : ;;
      *)
        say "⛔ git 신원 미설정(현재: ${WHO:-없음}) — 자동 커밋·올리기를 건너뜁니다 (변경은 로컬 보존)."
        say "   새 세션에서 /dz-personal-init 실행으로 신원(Amaranth 10 ID)을 정착하세요. (임시 우회: DZ_SYNC_ALLOW_ANON=1)"
        record "SKIP commit: anonymous identity (${WHO:-none})"
        return 1
        ;;
    esac
  fi
  say "로컬 변경 감지 → 자동 커밋"
  if [ "$DRYRUN" = "1" ]; then
    echo "    (dryrun) git add -A && git commit -m 'chore(sync): $WHO $TS 세션 동기화'"
    return 0
  fi

  # 훅 자가 활성 (v1.20.1) — core.hooksPath 미설정 클론은 pre-commit 가드(비밀·경로·루트·소실)가
  # 통째로 건너뛰어져 위반이 그대로 전사 배포된다 (2026-07-29 a10_err.txt 실사고). 동기화 때마다 멱등 봉합.
  if [ -x "$PROJECT_DIR/.githooks/pre-commit" ]; then
    _cur_hooks=$(git config core.hooksPath 2>/dev/null || true)
    if [ "$_cur_hooks" != ".githooks" ]; then
      git config core.hooksPath .githooks
      say "core.hooksPath 자가 활성(.githooks) — 이전: ${_cur_hooks:-미설정}"
      record "hooksPath self-heal (was: ${_cur_hooks:-unset})"
    fi
  fi

  git add -A

  # ---- 대량 되돌림 가드 (v1.27.0, 2026-08-28 신설) ----------------------------------
  # 배경(실사고 2026-08-27): 세션 종료 훅이 띄운 `git pull --rebase` 가 작업트리에 origin 판을
  #   다 써 넣은 직후 index·HEAD 를 갱신하기 전에 죽었다. 그러면 HEAD·index 는 내 커밋에 남고
  #   작업트리만 원격판이 되는데, git 은 이것을 「사람이 손으로 고친 미스테이징 변경」으로 읽는다.
  #   그대로 커밋하면 내 자산화를 지우는 커밋이 원격에 올라간다. 그날 대기 상태였던 것은
  #   리포트 1건(62줄) 삭제 + 자산화 200여 줄 되돌림이었고, 20시간 동안 아무 화면에도 뜨지 않았다.
  #   근거: 참고자료/리포트/2026-08-28-forge-동기화단절-작업트리롤백-복구.md §7
  if [ "${DZ_SYNC_ALLOW_MASS_REVERT:-0}" != "1" ]; then
    _rg_add=$(git diff --cached --numstat 2>/dev/null | awk '$1 ~ /^[0-9]+$/ {s+=$1} END {print s+0}')
    _rg_del=$(git diff --cached --numstat 2>/dev/null | awk '$2 ~ /^[0-9]+$/ {s+=$2} END {print s+0}')
    _rg_delf=$(git diff --cached --name-status --diff-filter=D 2>/dev/null | grep -c . || true)
    _rg_add=${_rg_add:-0}; _rg_del=${_rg_del:-0}; _rg_delf=${_rg_delf:-0}
    # 죽은 pull 지문 — 줄 수와 무관하게 「HEAD 는 앞서 있는데 작업트리는 원격판 복사」면 잡는다 (ⓒ)
    _rg_ahead=0; _rg_vh=0; _rg_vr=0; _rg_deadpull=0
    if git rev-parse --verify -q "origin/$BRANCH" >/dev/null 2>&1; then
      _rg_ahead=$(git rev-list --count "origin/$BRANCH..HEAD" 2>/dev/null || echo 0)
      _rg_vh=$(git diff --cached --name-only HEAD 2>/dev/null | grep -c . || true)
      _rg_vr=$(git diff --cached --name-only "origin/$BRANCH" 2>/dev/null | grep -c . || true)
      _rg_ahead=${_rg_ahead:-0}; _rg_vh=${_rg_vh:-0}; _rg_vr=${_rg_vr:-0}
      if [ "$_rg_ahead" -gt 0 ] && [ "$_rg_vh" -ge 3 ] && [ $(( _rg_vr * 3 )) -le "$_rg_vh" ]; then
        _rg_deadpull=1
      fi
    fi
    # ⓓ 원격에 없는 내 작업이 되돌아가는가 — 파일 기준 (v1.35.0, 2026-11-27 신설)
    # 계기(실측 2026-11-27 A1): 죽은 받기가 작업트리를 원격 옛 판으로 덮은 사이 레포체크 루틴이 정상 산출을
    #   써 넣자, 11:09 자동 커밋이 원격 미반영 A1 작업 20개 파일(회의록 3 · 보고서 12 등)을 지웠다.
    #   위 ⓐ~ⓒ 는 비율로 보므로 정상 추가 34,368줄이 실제 삭제 7,222줄을 가려 **셋 다 빠져나갔다.**
    # 판정: 병합기준점(MB=merge-base origin HEAD)..HEAD 가 바꾼 파일(= 원격에 아직 없는 내 작업) 중에서
    #   스테이징 결과가 다시 MB 판과 같아진 파일(삭제 포함)을 센다. 정상 편집은 내 작업을 더 고칠 뿐
    #   통째로 기준판으로 되돌리지 않는다. 문턱 DZ_SYNC_REVERT_FILES_MIN(기본 2) — 내가 만든 새 파일 1개를
    #   지우는 정상 정리는 통과시킨다.
    _rg_mine=0; _rg_mine_ex=""
    if [ "$_rg_ahead" -gt 0 ]; then
      _rg_mb="$(git merge-base "origin/$BRANCH" HEAD 2>/dev/null || true)"
      if [ -n "$_rg_mb" ]; then
        _rg_mine_list="$(comm -23 \
          <(git -c core.quotePath=false diff --name-only "$_rg_mb" HEAD 2>/dev/null | sort -u) \
          <(git -c core.quotePath=false diff --cached --name-only "$_rg_mb" 2>/dev/null | sort -u))"
        _rg_mine=$(printf '%s\n' "$_rg_mine_list" | grep -c . || true); _rg_mine=${_rg_mine:-0}
        _rg_mine_ex=$(printf '%s\n' "$_rg_mine_list" | sed '/^$/d' | head -3 | sed 's#.*/##' | paste -sd ',' - | sed 's/,/, /g')
      fi
    fi
    _rg_hit=""
    if [ "$_rg_deadpull" = "1" ]; then
      _rg_hit="작업트리가 origin/$BRANCH 를 베끼고 있음(원격과 ${_rg_vr}개 차이 / 내 커밋과 ${_rg_vh}개 차이)"
    elif [ "$_rg_mine" -ge "${DZ_SYNC_REVERT_FILES_MIN:-2}" ]; then
      _rg_hit="원격에 아직 없는 내 작업 ${_rg_mine}개 파일이 지워지거나 이전 판으로 되돌아감(예: ${_rg_mine_ex})"
    elif [ "$_rg_del" -ge 100 ] && [ "$_rg_del" -ge $(( _rg_add * 2 )) ]; then
      _rg_hit="삭제 ${_rg_del}줄이 추가 ${_rg_add}줄의 2배 이상"
    elif [ "$_rg_delf" -ge 1 ] && [ "$_rg_del" -ge 30 ] && [ "$_rg_del" -ge $(( _rg_add * 2 )) ]; then
      # v1.27.1: 종전에는 이 갈래도 100줄을 요구해 「62줄 리포트 통째 삭제 + 30줄 되돌림 = 92줄」이
      #   8줄 차이로 빠져나갔다(실측 2026-08-28). 파일이 사라지는 건은 문턱을 낮춘다.
      _rg_hit="추적 파일 ${_rg_delf}건 삭제 + 삭제 ${_rg_del}줄(추가 ${_rg_add}줄)"
    fi
    if [ -n "$_rg_hit" ]; then
      say "⛔ 대량 되돌림 감지 — 자동 커밋을 멈춥니다 (${_rg_hit})."
      say "   변경은 로컬에 그대로 있습니다. 무엇이 지워지는지 먼저 보세요:"
      say "     git diff HEAD --stat | tail -20"
      say "     git diff HEAD --name-status --diff-filter=D    # 사라지는 파일"
      if [ "$_rg_deadpull" = "1" ] || [ "$_rg_mine" -ge "${DZ_SYNC_REVERT_FILES_MIN:-2}" ]; then
        say "     git diff HEAD --name-status $(printf '%s' "${_rg_mb:-}" | cut -c1-9)..  # 원격에 없는 내 작업 중 되돌아가는 것"
        say "   ⛔ 중간에 죽은 git pull 의 자국입니다 — 이대로 커밋하면 내 커밋 ${_rg_ahead}건의 내용이 지워집니다."
        say "      ⛔ 복구 절차: 규칙/프로세스/Forge-GitLab-운영가이드.md §6.4 (3-way 병합으로 양쪽을 살립니다)"
      fi
      say "   ⚠️ 이 상태에서는 받기·올리기도 함께 멈춥니다 — 확인 전까지 동기화가 서 있습니다."
      say "   되돌림이 의도한 것이면 DZ_SYNC_ALLOW_MASS_REVERT=1 을 주고 다시 실행하세요."
      record "SKIP commit: mass-revert guard (${_rg_hit} · 파일삭제 ${_rg_delf})"
      git reset -q >/dev/null 2>&1 || true
      # v1.35.0: 가드가 세운 동기화도 연속 실패로 센다 — 종전에는 화면·로그에만 남아 방치되면 아무도 몰랐다
      fail_streak_bump "되돌림 가드 정지"
      return 1
    fi
  fi

  # 비밀스캔 사전 점검 — 차단 파일을 staged 에서 격리하고 나머지만 진행 (rc.21)
  local hook="$PROJECT_DIR/.githooks/pre-commit"
  if [ -x "$hook" ]; then
    local scan_output blocked_files blocked_count=0
    scan_output=$(bash "$hook" 2>&1 || true)
    blocked_files=$(printf '%s\n' "$scan_output" | sed -nE 's/^[[:space:]]*✗ 차단\([^)]+\): (.*)$/\1/p' | sort -u)
    if [ -n "$blocked_files" ]; then
      blocked_count=$(printf '%s\n' "$blocked_files" | sed '/^$/d' | wc -l | tr -d ' ')
      say "⚠️ 비밀스캔이 ${blocked_count}개 파일을 차단했습니다 — 격리 후 나머지만 진행합니다:"
      printf '%s\n' "$blocked_files" | while IFS= read -r f; do
        [ -n "$f" ] && echo "    - $f"
      done
      say "처리 방안:"
      say "  • 오탐이면 → 해당 파일을 .gitignore 에 추가 또는 *.example 로 분리"
      say "  • 진탐이면 → 비밀을 ~/.claude/ 등 트리 밖으로 옮기고 경로로 참조"
      say "  • 정책 SSoT(단일 출처): 규칙/프로세스/비밀정보-관리-표준.md"
      # 격리: staged 에서만 제거 (working tree 파일은 그대로 보존)
      printf '%s\n' "$blocked_files" | while IFS= read -r f; do
        [ -n "$f" ] && git restore --staged -- "$f" 2>/dev/null
      done
      record "BLOCKED ${blocked_count} files isolated → manual review needed"
      printf '%s\n' "$blocked_files" | while IFS= read -r f; do
        [ -n "$f" ] && record "  blocked: $f"
      done
      # 남은 staged 가 0이면 중단 (모두 차단된 경우)
      if [ -z "$(git diff --cached --name-only)" ]; then
        say "⚠️ 모든 변경이 비밀스캔에 차단됨 — 커밋할 게 남지 않아 중단 (작업은 로컬 보존)"
        return 1
      fi
      say "${blocked_count} 파일 격리 완료, 나머지로 커밋 진행"
    fi
  fi

  # 커밋 (pre-commit 이 다시 작동하지만, 차단 대상은 이미 격리됨)
  # v1.20.1: 실패 사유(pre-commit 차단 출력)를 삼키지 않고 표면화 — "조용한 실패" 계열 봉합
  _commit_err="$(mktemp "${TMPDIR:-/tmp}/dz-sync-commit.XXXXXX")"
  if git commit -m "chore(sync): $WHO $TS 세션 동기화" >/dev/null 2>"$_commit_err"; then
    say "커밋 완료"
    record "commit by $WHO"
    rm -f "$_commit_err"
    return 0
  fi
  say "⚠️ 커밋 실패 — 변경은 로컬에 그대로 보존됨. 차단 사유:"
  sed -n '1,12p' "$_commit_err" | sed 's/^/    /'
  record "commit FAIL (보존)"
  sed -n '1,6p' "$_commit_err" | while IFS= read -r _l; do record "  $_l"; done
  rm -f "$_commit_err"
  return 1
}

# ---- 2.0 받기 실패 원문을 개인 로그에 남긴다 (v1.33.5) ----
# 계기(2026-11-06 맥북 251): 받기가 내용 충돌로 멈췄는데 로그에는 `pull FAIL [잠금(ref lock)]` 한 줄뿐이라
#   첫 시도와 재시도가 각각 무엇으로 실패했는지 사후에 가릴 수 없었다(경위: 워크스페이스
#   참고자료/리포트/2026-11-11-forge-잠금재시도-충돌rebase-방치-5일-동기화중단-복구.md).
#   그래서 실패한 시도마다 stderr 원문 앞 2000자를 한 줄씩 남긴다.
# ⛔ 주소에 든 자격정보(`https://이름:토큰@…`)는 가린다 — 개인 로그도 다른 기기로 동기화된다.
_record_git_err() {   # $1=머리글 $2=stderr 원문
  if [ -z "${2:-}" ]; then record "$1: (stderr 비어 있음)"; return 0; fi
  record "$1 ↓"
  printf '%s\n' "$2" | sed -E 's#(://)[^/@[:space:]]+@#\1***@#g' | while IFS= read -r _l; do
    [ -n "$_l" ] && record "    $_l"
  done
  return 0
}

# ---- 2.1 받기 방식 고르기 (v1.34.0, 2026-11-27 신설) ----
# 계기(실측 2026-11-27 A1): 사람이 충돌을 손으로 풀어 만든 **병합 커밋**이 망 끊김으로 원격에 못 올라간 채 남자,
#   rebase 받기가 그 병합을 버리고 원래 충돌 커밋을 다시 적용해 **매 회차 같은 자리에서 충돌**했다
#   (09:11~11:13 9회 · 받기가 성공해야 올리기를 하므로 영원히 못 올라감 → 7시간 정지의 근본 원인).
# ⛔ `--rebase=merges` 로는 풀리지 않는다 — 병합 커밋을 「다시 병합」하므로 같은 충돌이 난다(2026-11-27 실험).
#   그래서 원격에 아직 없는 내 커밋 중에 병합 커밋이 **하나라도 있는 회차만** 병합 받기로 바꾼다.
#   평소(병합 커밋 없음)에는 종전 그대로 rebase — 전 임직원 이력에 병합 커밋이 늘지 않는다.
PULL_STRATEGY="rebase"
_choose_pull_strategy() {
  PULL_STRATEGY="rebase"
  git rev-parse -q --verify "refs/remotes/origin/$BRANCH" >/dev/null 2>&1 || return 0
  if [ -n "$(git rev-list --merges -n 1 "refs/remotes/origin/$BRANCH..HEAD" 2>/dev/null)" ]; then
    PULL_STRATEGY="merge"
  fi
}
_pull_args() {   # 현재 PULL_STRATEGY 에 맞는 pull 인자를 PULL_ARGS 배열에 채운다
  if [ "$PULL_STRATEGY" = "merge" ]; then
    PULL_ARGS=(pull --no-rebase --no-edit --autostash origin "$BRANCH")
  else
    PULL_ARGS=(pull --rebase --autostash origin "$BRANCH")
  fi
}

# 받기 1회 → 0=성공 1=실패. 실패하면 PULL_ERR 를 이 시도의 원문으로 바꾼다(최종 원인 분류는 마지막 실패 기준).
# $1 = 시도 이름(로그 머리글에 붙는다)
_pull_once() {
  local label="$1" ef err
  _choose_pull_strategy; _pull_args
  ef="$(mktemp "${TMPDIR:-/tmp}/dz-sync-pull.XXXXXX" 2>/dev/null)" || ef=""
  if [ -z "$ef" ]; then
    git "${GIT_NET[@]}" "${PULL_ARGS[@]}" >/dev/null 2>&1 && return 0
    record "pull FAIL 원문(${label}): 임시 파일을 만들지 못해 stderr 를 모으지 못함"
    return 1
  fi
  if git "${GIT_NET[@]}" "${PULL_ARGS[@]}" >/dev/null 2>"$ef"; then
    rm -f "$ef" 2>/dev/null || true
    return 0
  fi
  err="$(head -c 2000 "$ef" 2>/dev/null | tr -d '\r' || true)"
  rm -f "$ef" 2>/dev/null || true
  [ -n "$err" ] && PULL_ERR="$err"
  _record_git_err "pull FAIL 원문(${label})" "$err"
  return 1
}

# ---- 2. 원격 받기 (rebase + autostash) → 0=성공 2=충돌 3=기타실패 ----
# ⛔ 재시도 갈래도 실패하면 반드시 rebase 잔해를 본다 — 잔해가 남았는데 3 으로 빠지면 호출부가
#    handle_conflict(rebase --abort + 백업 브랜치)를 부르지 않아 분리된 HEAD 로 고착된다.
pull_rebase() {
  _choose_pull_strategy
  if [ "$PULL_STRATEGY" = "merge" ]; then
    say "원격 받기: git pull --no-rebase --autostash origin $BRANCH (원격에 없는 병합 커밋이 있어 병합으로 받습니다)"
    record "pull mode=merge (원격 미반영 범위에 병합 커밋 있음)"
  else
    say "원격 받기: git pull --rebase --autostash origin $BRANCH"
  fi
  if [ "$DRYRUN" = "1" ]; then echo "    (dryrun) git pull ($PULL_STRATEGY) --autostash"; return 0; fi
  # stderr 를 버리지 않고 캡처한다 — 실패 사유 구분 보고에 사용 (v1.17.0) · 원문은 개인 로그에도 (v1.33.5)
  if _pull_once "첫 시도"; then
    # git 은 autostash 복원 충돌이 나도 pull 을 성공(0)으로 끝낼 수 있다 → 잔존 미해결 즉시 복구 (rc.24)
    if [ -n "$(git ls-files -u 2>/dev/null)" ]; then
      say "받기는 끝났으나 autostash 복원 충돌 잔존 → 자동 복구 시도"
      auto_recover_unmerged || return 3
    fi
    say "원격 받기 완료"
    return 0
  fi
  if _rebase_left || _merge_left; then return 2; fi
  # autostash 복원(stash pop) 충돌로 미해결 파일이 남은 경우 → 자동 복구 후 1회 재시도 (rc.24)
  if [ -n "$(git ls-files -u 2>/dev/null)" ]; then
    if auto_recover_unmerged; then
      if _pull_once "미해결 복구 후 재시도"; then
        say "원격 받기 완료 (자동 복구 후 재시도 성공)"
        return 0
      fi
      if _rebase_left || _merge_left; then return 2; fi
    fi
  fi
  # 잠금(ref lock)이 원인이면 청소 후 1회 재시도 (v1.17.0 — 조용한 전면 중단의 실제 원인이었다)
  case "${PULL_ERR:-}" in
    *"cannot lock ref"*|*"unable to update local ref"*|*".lock"*)
      say "받기 실패 원인이 잠금으로 보입니다 → 죽은 잠금 청소 후 1회 재시도"
      clean_stale_locks
      if _pull_once "잠금 청소 후 재시도"; then
        say "원격 받기 완료 (잠금 청소 후 재시도 성공)"
        record "pull OK after stale-lock clean"
        return 0
      fi
      # 재시도가 충돌로 멈췄으면 잠금 실패가 아니라 충돌이다 → 충돌 처리(2)로 보낸다 (v1.33.5)
      #   종전에는 여기서 곧장 3 으로 빠져, 2026-11-06 맥북 251 이 분리된 HEAD 로 5일간 멈췄다.
      if _rebase_left || _merge_left; then
        say "잠금 청소 후 재시도가 충돌로 멈췄습니다 → 충돌 처리로 넘깁니다"
        record "pull retry after stale-lock clean stopped on conflict"
        return 2
      fi ;;
  esac
  return 3
}

# ---- 3. 충돌 처리: 멈춤 + 백업 브랜치 + 관리자 안내 ----
handle_conflict() {
  local bk="backup/sync-$(date +%Y%m%d-%H%M%S)"
  say "⚠️ 충돌 감지 — 누적 기록이면 양쪽 줄을 살려 합치고, 아니면 멈춥니다"
  if _merge_left; then
    # 병합 받기(v1.34.0)가 충돌로 멈춘 경우 — merge --abort 는 autostash 도 되돌려 놓는다
    git merge --abort >/dev/null 2>&1 || true
  fi
  git rebase --abort >/dev/null 2>&1 || true
  git branch "$bk" >/dev/null 2>&1 || true
  say "변경을 백업 브랜치에 보관: $bk"
  if auto_merge_append_only; then say "   되돌리려면 백업 브랜치 $bk 를 쓰세요"; return 0; fi
  say "   자동 병합하지 않은 이유: ${AM_WHY:-알 수 없음}"
  record "AUTOMERGE SKIP: ${AM_WHY:-?}"
  say "👉 관리자에게 문의하세요. 작업 내용은 보존되어 있습니다 (브랜치: $bk)."
  record "CONFLICT → backup $bk → 관리자 문의 필요"
  fail_streak_bump "충돌(백업 브랜치 $bk)"
  return 1
}

# ---- 3.9 올리기 전 타임라인 줄 삭제 검사 (v1.38.0) ----
# 지운 자리에 다른 기기의 추가가 없으면 충돌 없이 조용히 전 사용자에게 퍼진다 → 올리기 전에 멈춘다.
# 고쳐 쓴 줄·옮긴 줄(다른 파일 포함)은 통과. 실측(2026-09-01~12-30 타임라인 변경 2,281건): 걸리는 커밋 14개.
timeline_delete_guard() {   # 0=올려도 됨 1=멈춤
  [ "${DZ_SYNC_ALLOW_TIMELINE_DELETE:-0}" != "1" ] || return 0
  local up="refs/remotes/origin/$BRANCH" d a r f c total=0
  git rev-parse -q --verify "$up" >/dev/null 2>&1 || return 0
  d="$(mktemp -d "${TMPDIR:-/tmp}/dz-tl.XXXXXX")" || return 0
  : > "$d/hit"
  while IFS=$'\t' read -r -d '' a r f; do
    [ "$r" != "-" ] && [ "${r:-0}" -gt 0 ] 2>/dev/null && _am_allowed "$f" || continue
    git show "$up:$f" > "$d/b" 2>/dev/null || continue
    git show "HEAD:$f" > "$d/s" 2>/dev/null || : > "$d/s"
    # 다른 파일로 옮긴 줄(보관 파일 분리·이름 변경)
    git diff --no-color --no-ext-diff --no-renames -U0 "$up" HEAD -- . ":(exclude,literal)$f" 2>/dev/null | sed -n 's/^+//p' > "$d/p"
    _tl_lost "$d/b" "$d/s" "$d/p" > "$d/o"
    [ -s "$d/o" ] || continue
    c=$(wc -l < "$d/o" | tr -d ' '); total=$((total+c))
    printf '%s\t%s\n' "$c" "$f" >> "$d/hit"; sed 's/^/    - /' "$d/o" >> "$d/lines"
  done < <(git diff --no-renames --numstat -z "$up" HEAD 2>/dev/null)
  if [ "$total" -eq 0 ]; then rm -rf "$d"; return 0; fi
  say "⛔ 올리기 멈춤 — 타임라인의 기존 줄 ${total}개가 지워진 채 올라가려 합니다:"
  while IFS=$'\t' read -r c f; do say "   - $f (${c}줄)"; done < "$d/hit"
  sed -n '1,3p' "$d/lines" | while IFS= read -r a; do echo "   ${a:0:110}"; done
  say "   확인: git diff origin/$BRANCH HEAD -- '*_timeline.md'"
  say "   실수면 지워진 줄을 다시 넣으세요 — 다음 회차에 함께 올라갑니다."
  say "   의도한 삭제면 DZ_SYNC_ALLOW_TIMELINE_DELETE=1 을 주고 한 번 실행하세요. 커밋은 로컬에 있습니다."
  record "SKIP push: 타임라인 줄 삭제 ${total}줄"
  while IFS= read -r a; do record "$a"; done < "$d/lines"
  rm -rf "$d"
  fail_streak_bump "타임라인 줄 삭제 ${total}줄"
  return 1
}

# ---- 4. 올리기 ----
push_remote() {
  say "올리기: git push origin $BRANCH"
  if [ "$DRYRUN" = "1" ]; then echo "    (dryrun) git push"; return 0; fi
  timeline_delete_guard || return 5
  if git "${GIT_NET[@]}" push origin "$BRANCH" >/dev/null 2>&1; then
    say "✅ GitLab 반영 완료"
    record "push OK"
    fail_streak_reset
    return 0
  fi
  local perr
  perr="$(git "${GIT_NET[@]}" push origin "$BRANCH" 2>&1 >/dev/null | head -c 1000)"
  classify_git_error "$perr"
  say "⚠️ 올리기 실패 — 원인: ${ERR_KIND} · 로컬 커밋은 보존됨"
  say "   ${ERR_HINT}"
  record "push FAIL (보존) [${ERR_KIND}]"
  fail_streak_bump "올리기 실패: ${ERR_KIND}"
  warn_unpushed
  return 4
}

# ---- 오프라인(원격 도달 불가) 빠른 보존 ----
offline_pull() {
  say "오프라인(원격 ${CONNECT_TIMEOUT}s 내 무응답) — 받기 건너뜀, 현재 상태 유지"
  record "offline (pull skip)"
  # ⛔ 연속 실패로 세지 않는다 — 망 밖은 실패가 아니라 정상 보존이다 (사무실 밖 근무일마다
  #    환기가 쏟아지면 정작 봐야 할 때 안 보게 된다). 초기화도 하지 않는다 — 망이 끊긴 사이에
  #    이미 쌓여 있던 연속 실패를 지워 버리면 복귀 후 문턱까지 다시 세게 된다.
}
offline_sync() {
  say "오프라인(원격 ${CONNECT_TIMEOUT}s 내 무응답) — 로컬 커밋 보존, 올리기 보류 (망 연결 후 자동 재시도)"
  record "offline (commit kept, push deferred)"
  warn_unpushed   # 망 밖에서도 누적이 임계치를 넘으면 알린다 (v1.17.0)
}

# ================= 메인 =================
[ "$DRYRUN" = "1" ] && DRYTAG=" [DRYRUN]" || DRYTAG=""
say "모드=$MODE 대상=$PROJECT_DIR 사용자=$WHO$DRYTAG"

# ---- 세션 종료(SessionEnd)에서는 받기·올리기를 하지 않는다 (v1.36.0, 2026-12-14 신설) ----
# 계기(실측 2026-12-14 A1 11:30:54): Claude Code 는 SessionEnd 훅을 기본 1.5초에 끊는다
#   (2.1.237 실행 파일 `getSessionEndHookTimeoutMs` — `CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS` 가 없으면
#   SessionEnd 훅 timeout 최댓값, 하한 1500ms·상한 60000ms. 이 훅은 timeout 지정이 없어 1.5초).
#   그 안에 `pull --rebase` 가 원격판을 작업트리에 쓰다 끊겨 rebase 잔해 + 「작업트리만 원격판」 + 2MB 파일 0바이트를
#   남겼고 동기화가 2시간 넘게 멈췄다. 실행 일지상 SessionEnd 37회 전부 2초 이하로 잘려 있었다(Stop 은 최대 32초).
# 그래서 SessionEnd 는 로컬 커밋까지만 한다 — 커밋은 원격판을 작업트리에 쓰지 않으므로 중간에 끊겨도 작업트리가 상하지 않는다.
#   받기·올리기는 다음 세션의 SessionStart(받기)·Stop(커밋·받기·올리기) 가 이어서 한다. 망 점검(curl)도 건너뛴다.
# 되돌리기: DZ_SYNC_SESSIONEND_PULL=1 (종전처럼 SessionEnd 에서도 받기·올리기)
# 진단: 워크스페이스 참고자료/리포트/2026-12-14-A1-SessionEnd-받기중단-rebase잔해-진단.md
SESSIONEND_LOCAL=0
if [ "${HOOK_EVENT:-}" = "SessionEnd" ] && [ "${DZ_SYNC_SESSIONEND_PULL:-0}" != "1" ]; then SESSIONEND_LOCAL=1; fi

# 원격 도달성 선점검 (dryrun은 실제 네트워크를 쓰지 않으므로 점검 생략 · SessionEnd 로컬 전용이면 생략)
NET_OK=1
if [ "$DRYRUN" != "1" ] && [ "$SESSIONEND_LOCAL" != "1" ]; then
  if remote_reachable; then NET_OK=1; else NET_OK=0; fi
fi

# 중단된 이전 작업이 남긴 죽은 잠금을 먼저 청소 (v1.17.0 — 이게 있으면 받기가 전부 실패한다)
clean_stale_locks

# 이전 세션에서 남은 미해결(unmerged) 충돌이 있으면 무엇보다 먼저 자동 복구 (rc.24 —
# 방치 시 모든 pull 이 "unmerged files" 로 거부되어 자동 동기화가 조용히 전면 중단된다)
[ -n "$(git ls-files -u 2>/dev/null)" ] && auto_recover_unmerged || true
# 그래도 남았으면 여기서 멈춘다 (v1.38.0) — 이어 가면 자동 커밋의 `git add -A` 가 충돌 표식을 해결본으로 올린다
if [ "$DRYRUN" != "1" ] && [ -n "$(git ls-files -u 2>/dev/null)" ]; then
  say "⛔ 풀리지 않은 충돌이 있어 커밋·받기·올리기를 모두 멈춥니다 (파일은 그대로 있습니다)"
  record "STOP: unmerged 남음 → 수동 해소 필요"
  fail_streak_bump "풀리지 않은 충돌"
  exit 0
fi

case "$MODE" in
  pull)
    if [ "$SESSIONEND_LOCAL" = "1" ]; then
      say "세션 종료 — 받기는 다음 세션 시작으로 넘깁니다 (세션 종료 훅은 1.5초에 끊겨 받기가 중간에 죽을 수 있음)"
    elif [ "$NET_OK" = "0" ]; then
      offline_pull
    else
      rc=0; pull_rebase || rc=$?
      case "$rc" in
        # 올리기 멈춤이 걸려 있으면 초기화하지 않는다 (v1.38.0) — 받기 성공이 매 턴 횟수를 지워 경보가 안 나가는 것 방지
        0) if timeline_delete_guard; then fail_streak_reset; fi ;;
        2) handle_conflict || true ;;
        *) classify_git_error "${PULL_ERR:-}"
           say "⚠️ 원격 받기 실패 — 원인: ${ERR_KIND} · 현재 상태 유지"
           say "   ${ERR_HINT}"
           [ -n "${PULL_ERR:-}" ] && say "   (git: $(printf '%s' "$PULL_ERR" | head -1))"
           record "pull FAIL [${ERR_KIND}]"
           fail_streak_bump "받기 실패: ${ERR_KIND}"
           warn_unpushed ;;
      esac
    fi
    ;;
  sync|push|*)
    if commit_local; then
      if [ "$SESSIONEND_LOCAL" = "1" ]; then
        say "세션 종료 — 로컬 커밋까지만 합니다. 받기·올리기는 다음 세션이 이어서 합니다 (세션 종료 훅은 1.5초에 끊겨 받기가 중간에 죽을 수 있음)"
      elif [ "$NET_OK" = "0" ]; then
        offline_sync
      else
        rc=0; pull_rebase || rc=$?
        case "$rc" in
          0) push_remote || true ;;
          2) if handle_conflict; then push_remote || true; fi ;;
          *) classify_git_error "${PULL_ERR:-}"
             say "⚠️ 원격 받기 실패 — 원인: ${ERR_KIND} · 로컬 커밋 보존, 올리기 보류"
             say "   ${ERR_HINT}"
             [ -n "${PULL_ERR:-}" ] && say "   (git: $(printf '%s' "$PULL_ERR" | head -1))"
             record "pull FAIL (보존) [${ERR_KIND}]"
             fail_streak_bump "받기 실패: ${ERR_KIND}"
             warn_unpushed ;;
        esac
      fi
    fi
    ;;
esac
exit 0
