#!/usr/bin/env bash
#
# Commit Bot — script daily
#
# Maintenu par Kokou DENYO
# > https://github.com/EmD-228/commit-bot
#
# Basé sur le projet original de Steven Kneiser
# > https://github.com/theshteves/commit-bot
#
# Architecture :
#   - Ce projet (commit-bot) = code des outils.
#   - Le repo CIBLE (où les commits sont poussés) est défini par GITHUB_PERSO_REPO.
#     Le script clone ce repo dans TARGET_CLONE_DIR, modifie UNIQUEMENT
#     TARGET_LOG_FILE (par défaut notes.md), commit & push. README intact.
#
# Comportement :
#   1. Lit le nombre de contributions du jour sur le compte GitHub PRO via GraphQL.
#   2. Génère autant de commits dans le repo cible, moins les contributions
#      que cosmetic.sh produira pour les PRs (2 par PR).
#   3. Push avec l'identité PERSO.
#
# NE LIT JAMAIS le contenu de tes commits pro — uniquement les compteurs.
#
# Cron :
#   0 23 * * * /bin/bash /<chemin-absolu>/commit-bot/bot.sh >> bot.log 2>&1
#

set -euo pipefail

BOT_TAG="bot"
BOT_LABEL="Commit Bot"
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

require_commands curl jq git
load_env
require_vars GITHUB_PRO_USER GITHUB_PRO_TOKEN GITHUB_PERSO_USER GITHUB_PERSO_EMAIL \
    GITHUB_PERSO_REPO GITHUB_PERSO_TOKEN

log "Compte pro   : $GITHUB_PRO_USER"
log "Repo cible   : $GITHUB_PERSO_USER/$GITHUB_PERSO_REPO"
log "Clone local  : $TARGET_CLONE_DIR"
log "Fichier log  : $TARGET_LOG_FILE"

# --- Journée traitée ---
# Run tardif (après minuit) : on traite la veille et on antidate les commits à
# 23h30 de ce jour-là, au lieu de lire le compteur (≈ 0) d'une journée qui commence.
TODAY=$(target_date "%Y-%m-%d")
if is_late_run; then
    BACKDATE=true
    log "Run après minuit : traitement de la veille ($TODAY)"
else
    BACKDATE=false
fi
FROM="${TODAY}T00:00:00${TZ_OFFSET}"
TO="${TODAY}T23:59:59${TZ_OFFSET}"
log "Fenêtre      : $FROM → $TO"

# --- Contributions pro ---
# Si le compte pro est indisponible (désactivé, token expiré...), on ne
# plante pas : on bascule sur les commits fictifs (baseline) et on le
# signale dans les logs et le rapport Discord.
PRO_AVAILABLE=true
if ! response=$(query_contributions "$GITHUB_PRO_USER" "$GITHUB_PRO_TOKEN" "$FROM" "$TO" \
    "totalPullRequestContributions contributionCalendar{totalContributions}" 2>&1); then
    PRO_AVAILABLE=false
    log "Compte pro indisponible — bascule en commits fictifs"
    log "  (${response#[$BOT_TAG] ERREUR : })"
fi

if $PRO_AVAILABLE; then
    pro_total_num=$(echo "$response" | jq -r '.data.user.contributionsCollection.contributionCalendar.totalContributions // 0')
    pro_prs=$(echo "$response" | jq -r '.data.user.contributionsCollection.totalPullRequestContributions // 0')
    pro_total=$pro_total_num
    log "Contributions pro aujourd'hui : $pro_total (dont $pro_prs PR(s))"
else
    # Pas de compte pro : commits fictifs à la baseline, rien de réservé
    # à cosmetic.sh (pas de PR à refléter).
    # pro_total n'est utilisé que pour l'affichage Discord.
    pro_total_num=0
    pro_total="indisponible (mode autonome)"
    pro_prs=0
fi

# Les PRs sont reproduites par cosmetic.sh : 1 PR + 1 commit squash = 2
# contributions chacune (plafonné à MAX_PRS_PER_DAY). On les retire du total
# pour que le profil perso affiche le même total que le pro.
cosmetic_prs=$pro_prs
[ "$cosmetic_prs" -gt "$MAX_PRS_PER_DAY" ] && cosmetic_prs=$MAX_PRS_PER_DAY
reserved=$((2 * cosmetic_prs))
[ "$reserved" -gt 0 ] && log "Réservé à cosmetic.sh : $reserved contribution(s) ($cosmetic_prs PR(s))"

# --- Cible du jour ---
# Miroir : total pro moins les contributions réservées aux PRs.
mirror_commits=$((pro_total_num - reserved))
[ "$mirror_commits" -lt 0 ] && mirror_commits=0
[ "$mirror_commits" -gt "$MAX_COMMITS_PER_DAY" ] && mirror_commits=$MAX_COMMITS_PER_DAY

# Plancher : cible ALÉATOIRE dans [MIN, MAX], stable pour la journée donnée
# (déterministe sur la date) mais différente chaque jour → pas de ligne plate
# de 5 carrés quand le compte pro est inactif.
if [ "$MIN_COMMITS_PER_DAY" -gt 0 ]; then
    floor_total=$(daily_floor_target "$TODAY" "$MIN_COMMITS_PER_DAY" "$MAX_COMMITS_PER_DAY")
else
    floor_total=0
fi
floor_commits=$((floor_total - reserved))
[ "$floor_commits" -lt 0 ] && floor_commits=0
[ "$floor_commits" -gt "$MAX_COMMITS_PER_DAY" ] && floor_commits=$MAX_COMMITS_PER_DAY

if [ "$MIN_COMMITS_PER_DAY" -le 0 ]; then
    total=$mirror_commits
    log "Cible : miroir strict du pro ($total commit(s))"
elif [ "$pro_total_num" -ge "$MIN_COMMITS_PER_DAY" ]; then
    # Le pro est actif : on recopie exactement son activité.
    total=$mirror_commits
    log "Cible : miroir du pro ($total commit(s), pro=$pro_total_num)"
else
    # Pro inactif ou sous le plancher : on complète jusqu'à la cible tirée.
    total=$floor_commits
    [ "$mirror_commits" -gt "$total" ] && total=$mirror_commits
    log "Cible : plancher aléatoire ($total commit(s), tirage=$floor_total, min=$MIN_COMMITS_PER_DAY max=$MAX_COMMITS_PER_DAY)"
fi

# --- Clone cible (servira aussi à compter ce qui a déjà été fait) ---
prepare_target_clone

# --- Combien de commits ont déjà été créés aujourd'hui ? ---
# Source de vérité : l'historique git du repo cible — identique en local et en
# CI, donc jamais de doublon même si .bot_state est perdu ou divergent.
already_git=$({ git log --author="<${GITHUB_PERSO_EMAIL}>" --format='%ad %s' --date=format-local:%Y-%m-%d 2>/dev/null || true; } \
    | count_by_day "$(printf '%s\n' "${COMMIT_MESSAGES[@]}")" \
    | lookup_day "$TODAY")

# .bot_state : simple raccourci (format v2 : "DATE COUNT v2"). On retient le
# max des deux sources ; l'ancien format est ignoré.
state_file="$PROJECT_DIR/.bot_state"
state_date=""
state_count=0
state_ver=""
if [ -f "$state_file" ]; then
    read -r state_date state_count state_ver < "$state_file" || true
fi
already_state=0
if [ "$state_date" = "$TODAY" ] && [ "$state_ver" = "v2" ]; then
    already_state=$state_count
fi

already=$already_git
[ "$already_state" -gt "$already" ] && already=$already_state
log "Déjà créés aujourd'hui : $already (git: $already_git, état: $already_state)"

to_create=$((total - already))

if [ "$to_create" -le 0 ]; then
    log "Rien à faire (déjà créés aujourd'hui : $already / total : $total)"
    noop_fields=$(jq -nc --arg pro "$pro_total" --arg done "$already" --arg repo "$GITHUB_PERSO_USER/$GITHUB_PERSO_REPO" \
        '[{name:"Contributions pro", value:$pro, inline:true},
          {name:"Déjà miroirées", value:$done, inline:true},
          {name:"Repo cible", value:$repo, inline:false}]')
    notify_discord "Commit Bot — No-op" "Aucun nouveau commit à créer aujourd'hui." "$COLOR_NOOP" "$noop_fields"
    exit 0
fi

log "À créer : $to_create commit(s)"

# --- Commits ---
for i in $(seq 1 "$to_create"); do
    if $BACKDATE; then
        # 23:30:00, 23:30:01, … sur la journée traitée
        log_commit "$(pick_message)" \
            "$(printf '%sT23:%02d:%02d%s' "$TODAY" $((30 + i / 60)) $((i % 60)) "$TZ_OFFSET")"
    else
        log_commit "$(pick_message)"
        sleep 1
    fi
done

push_target

# --- Mise à jour de l'état ---
# Format v2 : "DATE COUNT v2" (COUNT = commits du bot créés aujourd'hui).
echo "$TODAY $((already_git + to_create)) v2" > "$state_file"

log "Terminé : $to_create commit(s) poussé(s) sur $GITHUB_PERSO_USER/$GITHUB_PERSO_REPO@$DEFAULT_BRANCH"

success_fields=$(jq -nc --arg pro "$pro_total" --arg created "$to_create" --arg repo "$GITHUB_PERSO_USER/$GITHUB_PERSO_REPO" --arg branch "$DEFAULT_BRANCH" \
    '[{name:"Contributions pro", value:$pro, inline:true},
      {name:"Commits créés", value:$created, inline:true},
      {name:"Repo cible", value:($repo + " (" + $branch + ")"), inline:false}]')
notify_discord "Commit Bot — Daily Sync" "Synchronisation quotidienne réussie." "$COLOR_SUCCESS" "$success_fields"
