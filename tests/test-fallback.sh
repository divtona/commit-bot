#!/usr/bin/env bash
#
# Tests du repli automatique quand le compte GitHub Pro est indisponible.
#
# Scénarios :
#   1. query_contributions() retourne 1 (au lieu de tuer le script) sur erreur API.
#   2. bot.sh : pro OK  → autant de commits que de contributions pro.
#   3. bot.sh : pro KO  → repli en commits fictifs (plancher aléatoire >= MIN),
#               exit 0, Discord "indisponible (mode autonome)".
#   4. weekly-summary.sh : pro KO → embed Discord sans champs pro vides.
#   5. daily_floor_target() : valeur dans [min,max], stable par jour, variable
#               d'un jour à l'autre.
#   6. bot.sh : pro=1 (sous le plancher) → on complète jusqu'à la cible tirée.
#   7. bot.sh : pro=5 (au plancher) → miroir exact, 5 commits.
#   8. bot.sh : pro=3 + 3 PRs → les contributions PR sont réservées, le solde
#               est complété en commits jusqu'à la cible du jour.
#   9. bot.sh : 2e run → 0 nouveau commit (dédupliqué via l'historique git).
#  10. bot.sh : 2e run sans .bot_state → 0 nouveau commit (git = source de vérité).
#
# Les appels réseau (GitHub GraphQL, Discord) et git (clone/push) sont mockés.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REAL_GIT="$(command -v git)"

PASS=0
FAIL=0
ok()   { echo "  PASS  $1"; PASS=$((PASS + 1)); }
ko()   { echo "  FAIL  $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else ko "$1 (attendu: '$3', obtenu: '$2')"; fi; }
contains() {
    if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else ko "$1 (texte absent: '$3')"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- Mocks ------------------------------------------------------------------
MOCK_BIN="$WORK/bin"
mkdir -p "$MOCK_BIN"

# curl : GraphQL pro → OK ou erreur selon $MOCK_PRO_MODE ; Discord → payload capturé
cat > "$MOCK_BIN/curl" <<'MOCK'
#!/usr/bin/env bash
url="${@: -1}"
payload=""
mode="none"
prev=""
for a in "$@"; do
    # Payload inline (-d) ou via fichier (--data-binary @fichier) : les deux
    # formes sont utilisees par notify_discord().
    if [ "$prev" = "-d" ]; then
        payload="$a"
        mode="inline"
    elif [ "$prev" = "--data-binary" ]; then
        mode="file"
        case "$a" in
            @*) [ -r "${a#@}" ] && payload="$(cat "${a#@}")" ;;
            *)  payload="$a" ;;
        esac
    fi
    prev="$a"
done
case "$url" in
    *api.github.com*)
        if printf '%s' "$payload" | grep -q "\"u\":\"$MOCK_PRO_USER\""; then
            if [ "${MOCK_PRO_MODE:-ko}" = "ok" ]; then
                echo '{"data":{"user":{"contributionsCollection":{"totalPullRequestContributions":'"${MOCK_PRO_PRS:-0}"',"contributionCalendar":{"totalContributions":'"${MOCK_PRO_TOTAL:-5}"'}}}}}'
            else
                echo '{"errors":[{"message":"Could not resolve to a User with the login of '"$MOCK_PRO_USER"'."}]}'
            fi
        else
            echo "$MOCK_PERSO_JSON"
        fi
        ;;
    *discord*)
        printf '%s' "$payload" > "$MOCK_DIR/discord.json"
        printf '%s' "$mode" > "$MOCK_DIR/discord_mode.txt"
        echo ok
        ;;
    *) echo ok ;;
esac
MOCK

# git : clone/ls-remote/fetch/reset/checkout/push simulés, le reste est réel
cat > "$MOCK_BIN/git" <<MOCK
#!/usr/bin/env bash
REAL_GIT="$REAL_GIT"
case "\$1" in
    clone)
        dir="\${@: -1}"
        mkdir -p "\$dir"
        cd "\$dir" || exit 1
        "\$REAL_GIT" init -q -b main
        "\$REAL_GIT" remote add origin https://example.invalid/notes.git
        echo "# notes" > notes.md
        "\$REAL_GIT" add notes.md
        "\$REAL_GIT" -c user.email=t@t -c user.name=t commit -qm "init"
        ;;
    ls-remote) echo "ref: refs/heads/main	HEAD" ;;
    fetch|reset|checkout|push) : ;;
    *) exec "\$REAL_GIT" "\$@" ;;
esac
MOCK

chmod +x "$MOCK_BIN/curl" "$MOCK_BIN/git"
export PATH="$MOCK_BIN:$PATH"
export MOCK_DIR="$WORK"
export MOCK_PRO_USER="pro-user"
export TZ=UTC
export MOCK_PERSO_JSON='{"data":{"user":{"contributionsCollection":{"contributionCalendar":{"totalContributions":7,"weeks":[{"contributionDays":[{"date":"2026-12-11","contributionCount":3}]}]}}}}}'

# Crée une copie isolée du projet avec un .env dédié.
make_sandbox() {
    local dir="$1"
    mkdir -p "$dir"
    cp "$PROJECT_DIR/bot.sh" "$PROJECT_DIR/weekly-summary.sh" "$dir/"
    mkdir -p "$dir/lib"
    cp "$PROJECT_DIR/lib/common.sh" "$dir/lib/"
    cat > "$dir/.env" <<ENV
GITHUB_PRO_USER=$MOCK_PRO_USER
GITHUB_PRO_TOKEN=pro-token
GITHUB_PERSO_USER=perso-user
GITHUB_PERSO_EMAIL=perso@example.com
GITHUB_PERSO_NAME=Perso
GITHUB_PERSO_REPO=notes
GITHUB_PERSO_TOKEN=perso-token
TARGET_CLONE_DIR=$dir/clone
TARGET_LOG_FILE=notes.md
MIN_COMMITS_PER_DAY=5
MAX_COMMITS_PER_DAY=10
MAX_PRS_PER_DAY=5
TZ=UTC
DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/test/test
ENV
}

# Date traitée par bot.sh : la veille si le run est "tardif" (avant
# LATE_RUN_CUTOFF_HOUR), sinon aujourd'hui. Reproduit ici pour les assertions.
bot_target_date() {
    local cutoff="${LATE_RUN_CUTOFF_HOUR:-6}"
    if [ "$(date +%H)" -lt "$cutoff" ]; then
        date -v-1d +%Y-%m-%d 2>/dev/null || date -d "1 day ago" +%Y-%m-%d
    else
        date +%Y-%m-%d
    fi
}

# Cible du jour tirée par daily_floor_target() (même fonction que le bot).
floor_target_for() {
    ( cd "$PROJECT_DIR" && BOT_TAG=test BOT_LABEL=Test \
      bash -c 'source lib/common.sh >/dev/null 2>&1; daily_floor_target "$1" "$2" "$3"' _ "$1" "$2" "$3" )
}
DAY="$(bot_target_date)"
FLOOR=$(floor_target_for "$DAY" 5 10)

# --- 1. query_contributions non fatale --------------------------------------
echo "1. query_contributions() non fatale"
(
    cd "$PROJECT_DIR" || exit 1
    BOT_TAG=test BOT_LABEL=Test
    # shellcheck source=../lib/common.sh
    source "$PROJECT_DIR/lib/common.sh"
    if query_contributions "pro-user" "token" "2026-12-11T00:00:00Z" "2026-12-11T23:59:59Z" "contributionYears" >/dev/null 2>&1; then
        echo "RETURNED_0"
    else
        echo "RETURNED_1"
    fi
) > "$WORK/qc.out" 2>/dev/null
check "query_contributions retourne 1 sur erreur API" "$(cat "$WORK/qc.out")" "RETURNED_1"

# --- 2. bot.sh avec pro disponible ------------------------------------------
echo "2. bot.sh — compte pro disponible"
SB1="$WORK/sb1"
make_sandbox "$SB1"
export MOCK_PRO_MODE=ok
export MOCK_PRO_TOTAL=5
export MOCK_PRO_PRS=0
( cd "$SB1" && bash bot.sh ) > "$WORK/bot_ok.log" 2>&1
check "bot.sh sort en 0" "$?" "0"
contains "bot.sh log le total pro" "$(cat "$WORK/bot_ok.log")" "Contributions pro aujourd'hui : 5"
N_COMMITS=$(cd "$SB1/clone" && "$REAL_GIT" rev-list --count HEAD)
check "bot.sh crée 5 commits (miroir du pro)" "$N_COMMITS" "6"

# --- 3. bot.sh avec pro indisponible ----------------------------------------
echo "3. bot.sh — compte pro indisponible (repli)"
SB2="$WORK/sb2"
make_sandbox "$SB2"
export MOCK_PRO_MODE=ko
rm -f "$MOCK_DIR/discord.json"
( cd "$SB2" && bash bot.sh ) > "$WORK/bot_ko.log" 2>&1
RC=$?
check "bot.sh sort en 0 malgré le pro KO" "$RC" "0"
contains "bot.sh annonce le repli" "$(cat "$WORK/bot_ko.log")" "bascule en commits fictifs"
N_COMMITS=$(cd "$SB2/clone" && "$REAL_GIT" rev-list --count HEAD)
check "bot.sh crée la cible tirée au hasard (>= 5)" "$N_COMMITS" "$((FLOOR + 1))"
if [ -f "$MOCK_DIR/discord.json" ]; then
    contains "Discord mentionne le mode autonome" "$(cat "$MOCK_DIR/discord.json")" "indisponible (mode autonome)"
else
    ko "Discord mentionne le mode autonome (payload absent)"
fi
# Le payload doit partir via --data-binary @fichier : en argument inline,
# curl.exe (Windows) reencode l'UTF-8 en ANSI et Discord repond 400.
check "Discord envoie le payload via un fichier (UTF-8 safe)" \
    "$(cat "$MOCK_DIR/discord_mode.txt" 2>/dev/null || echo absent)" "file"

# --- 4. weekly-summary.sh avec pro indisponible -----------------------------
echo "4. weekly-summary.sh — compte pro indisponible"
SB3="$WORK/sb3"
make_sandbox "$SB3"
rm -f "$MOCK_DIR/discord.json"
( cd "$SB3" && bash weekly-summary.sh ) > "$WORK/ws_ko.log" 2>&1
RC=$?
check "weekly-summary.sh sort en 0" "$RC" "0"
if [ -f "$MOCK_DIR/discord.json" ]; then
    PAYLOAD="$(cat "$MOCK_DIR/discord.json")"
    contains "embed indique le pro indisponible" "$PAYLOAD" "indisponible (mode autonome)"
    if printf '%s' "$PAYLOAD" | grep -q "Compte pro — total"; then
        ko "embed ne contient pas de champs pro vides"
    else
        ok "embed ne contient pas de champs pro vides"
    fi
else
    ko "embed Discord généré"
fi

# --- 5. daily_floor_target() ------------------------------------------------
echo "5. daily_floor_target() — plancher aléatoire"
FLOOR2=$(floor_target_for "$DAY" 5 10)
if [ "$FLOOR" -ge 5 ] && [ "$FLOOR" -le 10 ]; then
    ok "daily_floor_target renvoie une valeur dans [5,10] ($FLOOR)"
else
    ko "daily_floor_target hors de [5,10] ($FLOOR)"
fi
FLOOR2=$(floor_target_for "$DAY" 5 10)
check "daily_floor_target est stable pour une même date" "$FLOOR2" "$FLOOR"

# --- 6. bot.sh avec pro sous le plancher ------------------------------------
echo "6. bot.sh — pro sous le plancher (3 contributions, 1 PR)"
SB6="$WORK/sb6"
make_sandbox "$SB6"
export MOCK_PRO_MODE=ok
export MOCK_PRO_TOTAL=3
export MOCK_PRO_PRS=1
( cd "$SB6" && bash bot.sh ) > "$WORK/bot_low.log" 2>&1
RC=$?
check "bot.sh sort en 0" "$RC" "0"
# Contributions PR réservées (2) → le solde est complété en commits jusqu'à la
# cible du jour : FLOOR - 2.
N_COMMITS=$(cd "$SB6/clone" && "$REAL_GIT" rev-list --count HEAD)
check "bot.sh complète jusqu'à la cible tirée (PRs réservées)" "$N_COMMITS" "$((FLOOR - 2 + 1))"
contains "bot.sh annonce le plancher aléatoire" "$(cat "$WORK/bot_low.log")" "plancher aléatoire"

# --- 7. bot.sh : 2e run → aucun doublon -------------------------------------
echo "7. bot.sh — 2e run (déduplication)"
SB7="$WORK/sb7"
make_sandbox "$SB7"
export MOCK_PRO_MODE=ko
( cd "$SB7" && bash bot.sh ) > "$WORK/bot_r1.log" 2>&1
N1=$(cd "$SB7/clone" && "$REAL_GIT" rev-list --count HEAD)
( cd "$SB7" && bash bot.sh ) > "$WORK/bot_r2.log" 2>&1
N2=$(cd "$SB7/clone" && "$REAL_GIT" rev-list --count HEAD)
check "2e run ne crée aucun commit supplémentaire" "$N2" "$N1"

# --- 8. bot.sh : 2e run sans .bot_state → git reste la source de vérité ------
echo "8. bot.sh — 2e run sans .bot_state"
SB8="$WORK/sb8"
make_sandbox "$SB8"
export MOCK_PRO_MODE=ko
( cd "$SB8" && bash bot.sh ) > "$WORK/bot_s1.log" 2>&1
N1=$(cd "$SB8/clone" && "$REAL_GIT" rev-list --count HEAD)
rm -f "$SB8/.bot_state"
( cd "$SB8" && bash bot.sh ) > "$WORK/bot_s2.log" 2>&1
N2=$(cd "$SB8/clone" && "$REAL_GIT" rev-list --count HEAD)
check "2e run sans .bot_state ne crée aucun commit" "$N2" "$N1"

# --- Bilan ------------------------------------------------------------------
echo
echo "Résultat : $PASS réussis, $FAIL échoués"
[ "$FAIL" -eq 0 ]
