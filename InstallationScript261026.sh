#!/bin/bash
#
# Installation et configuration de Zabbix Agent 2 (7.0) - AlmaLinux / RHEL 9 et 10.
# Version corrigee de InstallationScript100226.sh :
#   - le nom d'hote est remplace meme si la ligne Hostname= est commentee avec un espace
#     ("# Hostname=") ou contient deja une ancienne valeur ;
#   - le service est REDEMARRE (enable --now ne relit pas la configuration d'un agent
#     deja demarre, et le journal affichait alors l'ancien nom) ;
#   - le depot Zabbix est choisi d'apres la version de l'OS (el9 / el10) ;
#   - le nom saisi est compare a celui annonce par l'agent dans son journal.
#
#   - le nom d'hote est construit par questions (client, site, application, numero)
#     et doit respecter la nomenclature, sans contournement possible.
#
# Nomenclature (reference : Manuel_Proxy_SNMP_RFID.md, section Nomenclature) :
#   client-<client>[-<site>]-<application>[-<NN>]
#   ex. client-eternity-ubimanager, client-locatex-angouleme-ubimanager, client-alpla-srv-02
#   - <client>      : code client, minuscules et chiffres, sans tiret
#   - <site>        : uniquement si le client a plusieurs sites supervises
#   - <application> : valeur de la liste APPLICATIONS ci-dessous
#   - <NN>          : uniquement si plusieurs machines portent la meme application chez ce client/site
#
# Usage interactif :  sudo bash InstallationScript261026.sh
# Usage automatise :  sudo CLIENT=eternity APPLICATION=ubimanager ZABBIX_SERVER=zabbix.pageup.tech \
#                          bash InstallationScript261026.sh          (SITE et NUM facultatifs)
#                ou :  sudo AGENT_NAME=client-eternity-ubimanager ZABBIX_SERVER=... bash InstallationScript261026.sh

set -u

# --- Variables de configuration ---------------------------------------------
ZABBIX_VERSION="7.0"
CONFIG_FILE="/etc/zabbix/zabbix_agent2.conf"
INCLUDE_DIR="/etc/zabbix/zabbix_agent2.d"
LOG_FILE="/var/log/zabbix/zabbix_agent2.log"
MAX_CLOCK_DRIFT=60      # ecart d'horloge tolere, en secondes

# Applications autorisees : toute nouvelle valeur doit d'abord etre ajoutee au manuel.
APPLICATIONS=(ubimanager ubitrans srv)
APP_ALT=$(IFS='|'; echo "${APPLICATIONS[*]}")
NAME_REGEX="^client-[a-z0-9]+(-[a-z0-9]+)?-(${APP_ALT})(-[0-9]{2})?\$"

if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

# --- Fonctions ---------------------------------------------------------------
die()  { echo "Erreur : $*" >&2; exit 1; }
warn() { echo "Attention : $*" >&2; }

# normalize TEXTE : minuscules, accents retires, seuls a-z et 0-9 conserves.
normalize() {
    printf '%s' "$1" \
        | LC_ALL=C.UTF-8 sed -e 's/[àâä]/a/g;s/[éèêë]/e/g;s/[îï]/i/g;s/[ôö]/o/g;s/[ùûü]/u/g;s/ç/c/g' \
                             -e 's/[ÀÂÄ]/a/g;s/[ÉÈÊË]/e/g;s/[ÎÏ]/i/g;s/[ÔÖ]/o/g;s/[ÙÛÜ]/u/g;s/Ç/c/g' \
        | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cd 'a-z0-9'
}

# set_param CLE VALEUR FICHIER
# - ligne active CLE= existante : remplacee (doublons supprimes) ;
# - sinon ligne commentee "# CLE=" (avec ou sans espace) : ligne active inseree apres ;
# - sinon ajoutee en fin de fichier.
set_param() {
    local key="$1" value="$2" file="$3" tmp
    tmp=$(mktemp) || die "Impossible de creer un fichier temporaire."
    if $SUDO grep -qE "^[[:space:]]*${key}=" "$file"; then
        $SUDO awk -v key="$key" -v val="$value" '
            $0 ~ "^[[:space:]]*" key "=" { if (!done) { print key "=" val; done = 1 } ; next }
            { print }' "$file" > "$tmp"
    elif $SUDO grep -qE "^[[:space:]]*#[[:space:]]*${key}=" "$file"; then
        $SUDO awk -v key="$key" -v val="$value" '
            { print }
            !done && $0 ~ "^[[:space:]]*#[[:space:]]*" key "=" { print key "=" val; done = 1 }' "$file" > "$tmp"
    else
        { $SUDO cat "$file"; printf '%s=%s\n' "$key" "$value"; } > "$tmp"
    fi
    $SUDO tee "$file" < "$tmp" > /dev/null
    rm -f "$tmp"
}

# check_clock HOTE : une horloge fausse date mal toutes les mesures.
# Compare l'heure locale a l'en-tete Date du serveur web de HOTE, s'il repond.
# -k : seule l'heure est lue, et une horloge fausse peut faire echouer la validation du certificat.
check_clock() {
    local host="$1" remote remote_ts drift
    if [ "$(timedatectl show -p NTPSynchronized --value 2> /dev/null)" = "yes" ]; then
        echo "Horloge : synchronisee (NTP)."
    else
        warn "horloge non synchronisee par NTP. Verifier : timedatectl ; chronyc sources"
    fi
    remote=$(curl -skI --max-time 5 "https://${host}/" 2> /dev/null | tr -d '\r' | sed -n 's/^[Dd]ate: //p' | head -n 1)
    [ -n "$remote" ] && remote_ts=$(date -d "$remote" +%s 2> /dev/null) || return 0
    drift=$(( $(date +%s) - remote_ts ))
    if [ "${drift#-}" -gt "$MAX_CLOCK_DRIFT" ]; then
        warn "ecart d'horloge de ${drift} s avec ${host} : les mesures seront mal datees, corriger l'heure."
    else
        echo "Horloge : ecart de ${drift} s avec ${host}, correct."
    fi
}

echo "--- Installation et configuration de Zabbix Agent 2 ---"

# --- 0. Controles et saisies -----------------------------------------------------
OS_MAJOR=$(rpm -E '%{rhel}' 2>/dev/null)
case "$OS_MAJOR" in
    9|10) ;;
    *) die "Systeme non pris en charge (AlmaLinux / RHEL 9 ou 10 attendu, detecte : '${OS_MAJOR}')." ;;
esac

AGENT_NAME="${AGENT_NAME:-}"
ZABBIX_SERVER="${ZABBIX_SERVER:-}"
CLIENT="${CLIENT:-}"; SITE="${SITE:-}"; APPLICATION="${APPLICATION:-}"; NUM="${NUM:-}"

if [ -z "$AGENT_NAME" ]; then
    echo "Nom d'hote - nomenclature : client-<client>[-<site>]-<application>[-<NN>]"

    if [ -z "$CLIENT" ]; then
        [ -t 0 ] || die "Pas de terminal : definir CLIENT et APPLICATION (ou AGENT_NAME)."
        read -r -p "Code client (ex. eternity, alpla, locatex) : " CLIENT
    fi
    CLIENT=$(normalize "$CLIENT")
    [ -n "$CLIENT" ] || die "Le code client ne peut pas etre vide."

    if [ -z "$SITE" ] && [ -t 0 ]; then
        read -r -p "Site (uniquement si ce client a plusieurs sites supervises, sinon Entree) : " SITE
    fi
    SITE=$(normalize "$SITE")

    if [ -z "$APPLICATION" ]; then
        [ -t 0 ] || die "Pas de terminal : definir APPLICATION (${APPLICATIONS[*]})."
        echo "Application :"
        i=1; for a in "${APPLICATIONS[@]}"; do echo "  $i) $a"; i=$((i + 1)); done
        read -r -p "Numero de l'application : " CHOIX
        [[ "$CHOIX" =~ ^[0-9]+$ ]] && [ "$CHOIX" -ge 1 ] && [ "$CHOIX" -le "${#APPLICATIONS[@]}" ] \
            || die "Choix invalide."
        APPLICATION="${APPLICATIONS[$((CHOIX - 1))]}"
    fi
    APPLICATION=$(normalize "$APPLICATION")

    if [ -z "$NUM" ] && [ -t 0 ]; then
        read -r -p "Numero d'instance (uniquement si plusieurs machines ${APPLICATION} chez ce client, sinon Entree) : " NUM
    fi
    if [ -n "$NUM" ]; then
        [[ "$NUM" =~ ^[0-9]{1,2}$ ]] && [ "$((10#$NUM))" -ge 1 ] || die "Numero invalide (1 a 99)."
        NUM=$(printf '%02d' "$((10#$NUM))")
    fi

    AGENT_NAME="client-${CLIENT}${SITE:+-$SITE}-${APPLICATION}${NUM:+-$NUM}"
    if [ -t 0 ]; then
        read -r -p "Nom genere : ${AGENT_NAME}. Confirmer ? [O/n] " REPONSE
        case "${REPONSE:-O}" in
            n|N) die "Abandon : nom non confirme." ;;
        esac
    fi
fi
AGENT_NAME=$(printf '%s' "$AGENT_NAME" | tr -d '[:space:]')

if ! [[ "$AGENT_NAME" =~ $NAME_REGEX ]]; then
    die "'${AGENT_NAME}' ne respecte pas la nomenclature client-<client>[-<site>]-<application>[-<NN>] (applications : ${APPLICATIONS[*]})."
fi

if [ -z "$ZABBIX_SERVER" ]; then
    [ -t 0 ] || die "Pas de terminal : definir la variable ZABBIX_SERVER."
    read -r -p "Adresse du serveur ou du proxy Zabbix (ex. 192.168.1.50) : " ZABBIX_SERVER
fi
ZABBIX_SERVER=$(printf '%s' "$ZABBIX_SERVER" | tr -d '[:space:]')
[ -n "$ZABBIX_SERVER" ] || die "L'adresse du serveur ou du proxy ne peut pas etre vide."

echo "Nom d'hote : ${AGENT_NAME}"
echo "Serveur    : ${ZABBIX_SERVER}"

# --- 1-2. Installation (Internet requis) -----------------------------------------------
echo "1/6 : Installation du depot Zabbix ${ZABBIX_VERSION} (el${OS_MAJOR})..."
REPO_URL="https://repo.zabbix.com/zabbix/${ZABBIX_VERSION}/rhel/${OS_MAJOR}/x86_64/zabbix-release-latest-${ZABBIX_VERSION}.el${OS_MAJOR}.noarch.rpm"
if ! $SUDO dnf install -y "$REPO_URL"; then
    die "Echec de l'installation du depot Zabbix (${REPO_URL})."
fi

# EPEL fournit aussi des paquets zabbix* : on les exclut pour garder ceux du depot officiel.
if rpm -q epel-release > /dev/null 2>&1; then
    $SUDO dnf config-manager --save --setopt='epel.excludepkgs=zabbix*' > /dev/null 2>&1 \
        || warn "Impossible d'exclure zabbix* du depot EPEL (dnf-plugins-core absent ?)."
fi

echo "2/6 : Installation de Zabbix Agent 2 et de ses plugins..."
if ! { $SUDO dnf clean all > /dev/null && $SUDO dnf install -y zabbix-agent2 'zabbix-agent2-plugin-*'; }; then
    die "Echec de l'installation des paquets zabbix-agent2."
fi

# --- 3. Configuration --------------------------------------------------------------------
echo "3/6 : Configuration de ${CONFIG_FILE}..."
[ -f "$CONFIG_FILE" ] || die "Fichier de configuration introuvable : ${CONFIG_FILE}."

BACKUP="${CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
$SUDO cp -p "$CONFIG_FILE" "$BACKUP" && echo "Sauvegarde : ${BACKUP}"

set_param Server       "$ZABBIX_SERVER" "$CONFIG_FILE"
set_param ServerActive "$ZABBIX_SERVER" "$CONFIG_FILE"
set_param Hostname     "$AGENT_NAME"    "$CONFIG_FILE"

# HostnameItem prendrait le pas sur Hostname : on le commente s'il est actif.
$SUDO sed -i -E 's/^[[:space:]]*HostnameItem=/# HostnameItem=/' "$CONFIG_FILE"

# Une definition en double dans les fichiers inclus pourrait redefinir le nom.
if [ -d "$INCLUDE_DIR" ]; then
    DOUBLONS=$($SUDO grep -rnE '^(Server|ServerActive|Hostname|HostnameItem)=' "$INCLUDE_DIR" 2>/dev/null)
    if [ -n "$DOUBLONS" ]; then
        warn "Parametres redefinis dans ${INCLUDE_DIR} :"
        echo "$DOUBLONS" >&2
    fi
fi

echo "Configuration mise a jour :"
$SUDO grep -E '^(Server|ServerActive|Hostname)=' "$CONFIG_FILE"

# --- 4. Droits pour le plugin Docker ----------------------------------------------------------
echo "4/6 : Droits pour la supervision Docker..."
if getent group docker > /dev/null; then
    echo "Ajout de l'utilisateur 'zabbix' au groupe 'docker'..."
    $SUDO usermod -aG docker zabbix
else
    echo "Groupe docker absent : etape ignoree."
fi

# --- 5. Service ------------------------------------------------------------------------------------
echo "5/6 : Activation et redemarrage du service zabbix-agent2..."
$SUDO systemctl enable zabbix-agent2 || die "Impossible d'activer zabbix-agent2."
# restart (et non enable --now) : un agent deja demarre doit relire la configuration,
# et le groupe docker n'est pris en compte qu'au redemarrage.
$SUDO systemctl restart zabbix-agent2 || die "Impossible de demarrer zabbix-agent2."
sleep 3
if ! $SUDO systemctl is-active --quiet zabbix-agent2; then
    $SUDO journalctl -u zabbix-agent2 -n 20 --no-pager >&2
    die "zabbix-agent2 n'est pas actif apres le demarrage."
fi
echo "Zabbix Agent 2 est actif."

# --- 6. Pare-feu (facultatif, utile pour les controles passifs) ------------------------------
echo "6/6 : Pare-feu (si firewalld est actif)..."
if command -v firewall-cmd > /dev/null 2>&1 && $SUDO systemctl is-active --quiet firewalld; then
    if $SUDO firewall-cmd --permanent --add-port=10050/tcp && $SUDO firewall-cmd --reload; then
        echo "Regle ajoutee pour l'agent Zabbix (10050/tcp)."
    fi
fi

# --- Verifications finales : horloge et nom annonce par l'agent ----------------------------------
echo "--- Installation terminee ---"
check_clock "${ZABBIX_SERVER%%[,;:]*}"
ANNONCE=$($SUDO grep -i 'hostname: \[' "$LOG_FILE" 2> /dev/null | tail -n 1 | sed -n 's/.*hostname: \[\(.*\)\].*/\1/p')
if [ "$ANNONCE" = "$AGENT_NAME" ]; then
    echo "Verification : l'agent annonce bien le nom '${ANNONCE}'."
else
    warn "l'agent annonce '${ANNONCE:-<inconnu>}' au lieu de '${AGENT_NAME}'."
    warn "Verifier : grep -rn '^Hostname=' /etc/zabbix/   puis   systemctl restart zabbix-agent2"
fi

exit 0
