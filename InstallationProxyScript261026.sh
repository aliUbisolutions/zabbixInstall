#!/bin/bash
#
# Installation et configuration d'un proxy Zabbix 7.0 (mode actif, base SQLite3)
# AlmaLinux / RHEL 9 et 10.
#
# Nomenclature (reference : Manuel_Proxy_SNMP_RFID.md, section Nomenclature) :
#   client-<client>[-<site>]-proxy-<NN>        ex. client-eternity-proxy-01
#   - <client> : code client, minuscules et chiffres, sans tiret
#   - <site>   : uniquement si le client a plusieurs sites supervises
#   - <NN>     : numero a deux chiffres, obligatoire, a partir de 01
#
# Usage interactif :
#   sudo bash InstallationProxyScript261026.sh
#
# Machine sans Internet : installer d'abord les RPM (manuel, section Installation hors ligne),
# puis lancer le script, qui ne fait alors que la configuration.
#
# Usage automatise (SITE, NUM, READER_IP, SNMP_COMMUNITY facultatifs ; NUM vaut 01 par defaut) :
#   sudo CLIENT=eternity ZABBIX_SERVER=zabbix.pageup.tech bash InstallationProxyScript261026.sh
#   ou : sudo PROXY_NAME=client-eternity-proxy-01 ZABBIX_SERVER=... bash InstallationProxyScript261026.sh

set -u

# --- Variables de configuration ---------------------------------------------
ZABBIX_VERSION="7.0"
CONFIG_FILE="/etc/zabbix/zabbix_proxy.conf"
INCLUDE_DIR="/etc/zabbix/zabbix_proxy.d"
DB_DIR="/var/lib/zabbix"
DB_FILE="${DB_DIR}/zabbix_proxy.db"
LOG_FILE="/var/log/zabbix/zabbix_proxy.log"
DEFAULT_SERVER="zabbix.pageup.tech"
NAME_REGEX='^client-[a-z0-9]+(-[a-z0-9]+)?-proxy-[0-9]{2}$'
READER_TEMPLATE="UbiSolutions - SNMP Impinj - Laundry"
MAX_CLOCK_DRIFT=60      # ecart d'horloge tolere, en secondes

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
# - si une ligne active CLE= existe : elle est remplacee (les doublons sont supprimes) ;
# - sinon, si une ligne commentee "# CLE=" existe (avec ou sans espace apres le #) :
#   la ligne active est inseree juste apres ;
# - sinon la ligne est ajoutee en fin de fichier.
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

# describe_snmp SORTIE_SNMPGET : dit si l'equipement est un lecteur Impinj.
# 25882 est le numero de fabricant d'Impinj dans sysObjectID.
describe_snmp() {
    case "$1" in
        *.1.3.6.1.4.1.25882.*|*Speedway*)
            echo "Equipement reconnu : lecteur Impinj (type rfid, modele ${READER_TEMPLATE})." ;;
        *)
            warn "cet equipement repond en SNMP mais n'est pas un lecteur Impinj reconnu : ne pas lui donner le type rfid ni le modele Impinj." ;;
    esac
}

echo "--- Installation et configuration d'un proxy Zabbix ${ZABBIX_VERSION} (actif, SQLite) ---"

# --- 0. Controles et saisies ---------------------------------------------------
OS_MAJOR=$(rpm -E '%{rhel}' 2>/dev/null)
case "$OS_MAJOR" in
    9|10) ;;
    *) die "Systeme non pris en charge (AlmaLinux / RHEL 9 ou 10 attendu, detecte : '${OS_MAJOR}')." ;;
esac

PROXY_NAME="${PROXY_NAME:-}"
ZABBIX_SERVER="${ZABBIX_SERVER:-}"
CLIENT="${CLIENT:-}"; SITE="${SITE:-}"; NUM="${NUM:-}"

if [ -z "$PROXY_NAME" ]; then
    echo "Nom du proxy - nomenclature : client-<client>[-<site>]-proxy-<NN>"

    if [ -z "$CLIENT" ]; then
        [ -t 0 ] || die "Pas de terminal : definir CLIENT (ou PROXY_NAME)."
        read -r -p "Code client (ex. eternity, alpla, locatex) : " CLIENT
    fi
    CLIENT=$(normalize "$CLIENT")
    [ -n "$CLIENT" ] || die "Le code client ne peut pas etre vide."

    if [ -z "$SITE" ] && [ -t 0 ]; then
        read -r -p "Site (uniquement si ce client a plusieurs sites supervises, sinon Entree) : " SITE
    fi
    SITE=$(normalize "$SITE")

    if [ -z "$NUM" ] && [ -t 0 ]; then
        read -r -p "Numero du proxy [01] : " NUM
    fi
    NUM="${NUM:-1}"
    [[ "$NUM" =~ ^[0-9]{1,2}$ ]] && [ "$((10#$NUM))" -ge 1 ] || die "Numero invalide (1 a 99)."
    NUM=$(printf '%02d' "$((10#$NUM))")

    PROXY_NAME="client-${CLIENT}${SITE:+-$SITE}-proxy-${NUM}"
    if [ -t 0 ]; then
        read -r -p "Nom genere : ${PROXY_NAME}. Confirmer ? [O/n] " REPONSE
        case "${REPONSE:-O}" in
            n|N) die "Abandon : nom non confirme." ;;
        esac
    fi
fi
PROXY_NAME=$(printf '%s' "$PROXY_NAME" | tr -d '[:space:]')

if ! [[ "$PROXY_NAME" =~ $NAME_REGEX ]]; then
    die "'${PROXY_NAME}' ne respecte pas la nomenclature client-<client>[-<site>]-proxy-<NN>."
fi

if [ -z "$ZABBIX_SERVER" ] && [ -t 0 ]; then
    read -r -p "Adresse du serveur Zabbix [${DEFAULT_SERVER}] : " ZABBIX_SERVER
fi
ZABBIX_SERVER=$(printf '%s' "${ZABBIX_SERVER:-$DEFAULT_SERVER}" | tr -d '[:space:]')

SERVER_HOST="${ZABBIX_SERVER%%:*}"
SERVER_PORT=10051
case "$ZABBIX_SERVER" in
    *:*) SERVER_PORT="${ZABBIX_SERVER##*:}" ;;
esac

echo "Nom du proxy : ${PROXY_NAME}"
echo "Serveur      : ${ZABBIX_SERVER}"

# --- 1-2. Depot et paquets ------------------------------------------------------
# Machine hors ligne : les RPM sont installes a la main avant le script, qui detecte alors
# le paquet et passe directement a la configuration.
if rpm -q zabbix-proxy-sqlite3 > /dev/null 2>&1; then
    INSTALLED_VER=$(rpm -q --qf '%{VERSION}' zabbix-proxy-sqlite3)
    case "$INSTALLED_VER" in
        "${ZABBIX_VERSION}".*) ;;
        *) die "zabbix-proxy-sqlite3 ${INSTALLED_VER} deja installe, version ${ZABBIX_VERSION} attendue (celle du serveur).
       Verifier qu'il ne sert pas, puis le retirer : sudo dnf remove zabbix-proxy-sqlite3, et relancer le script." ;;
    esac
    echo "1-2/6 : $(rpm -q zabbix-proxy-sqlite3) deja installe : depot et paquets ignores."
    command -v snmpget > /dev/null 2>&1 || warn "net-snmp-utils absent : le test SNMP final sera ignore."
else
    echo "1/6 : Installation du depot Zabbix ${ZABBIX_VERSION} (el${OS_MAJOR})..."
    REPO_URL="https://repo.zabbix.com/zabbix/${ZABBIX_VERSION}/rhel/${OS_MAJOR}/x86_64/zabbix-release-latest-${ZABBIX_VERSION}.el${OS_MAJOR}.noarch.rpm"
    if ! $SUDO dnf install -y "$REPO_URL"; then
        die "Echec de l'installation du depot Zabbix (${REPO_URL}). Machine sans Internet : voir Installation hors ligne dans le manuel."
    fi

    # EPEL fournit aussi des paquets zabbix* : on les exclut pour garder ceux du depot officiel.
    if rpm -q epel-release > /dev/null 2>&1; then
        $SUDO dnf config-manager --save --setopt='epel.excludepkgs=zabbix*' > /dev/null 2>&1 \
            || warn "Impossible d'exclure zabbix* du depot EPEL (dnf-plugins-core absent ?)."
    fi

    echo "2/6 : Installation de zabbix-proxy-sqlite3 et des outils SNMP..."
    if ! { $SUDO dnf clean all > /dev/null && $SUDO dnf install -y zabbix-proxy-sqlite3 net-snmp-utils; }; then
        die "Echec de l'installation des paquets."
    fi
fi

# --- 3. Configuration ------------------------------------------------------------
echo "3/6 : Configuration de ${CONFIG_FILE}..."
$SUDO test -f "$CONFIG_FILE" || die "Fichier de configuration introuvable : ${CONFIG_FILE} (paquet d'une autre origine que repo.zabbix.com ?)."

BACKUP="${CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
$SUDO cp -p "$CONFIG_FILE" "$BACKUP" && echo "Sauvegarde : ${BACKUP}"

set_param ProxyMode 0               "$CONFIG_FILE"
set_param Server    "$ZABBIX_SERVER" "$CONFIG_FILE"
set_param Hostname  "$PROXY_NAME"    "$CONFIG_FILE"
set_param DBName    "$DB_FILE"       "$CONFIG_FILE"

# Une definition en double dans les fichiers inclus prendrait le pas sur le fichier principal.
if [ -d "$INCLUDE_DIR" ]; then
    DOUBLONS=$($SUDO grep -rnE '^(ProxyMode|Server|Hostname|DBName)=' "$INCLUDE_DIR" 2>/dev/null)
    if [ -n "$DOUBLONS" ]; then
        warn "Parametres redefinis dans ${INCLUDE_DIR} :"
        echo "$DOUBLONS" >&2
    fi
fi

# --- 4. Base SQLite et SELinux ---------------------------------------------------
echo "4/6 : Preparation de la base SQLite et de SELinux..."
$SUDO install -d -o zabbix -g zabbix -m 0750 "$DB_DIR" || die "Impossible de creer ${DB_DIR}."
if $SUDO test -s "$DB_FILE"; then
    warn "${DB_FILE} existe deja : la base est conservee (la supprimer pour repartir de zero)."
fi

if command -v getenforce > /dev/null 2>&1 && [ "$(getenforce)" != "Disabled" ]; then
    $SUDO restorecon -R "$DB_DIR" > /dev/null 2>&1
    if getsebool zabbix_can_network > /dev/null 2>&1; then
        $SUDO setsebool -P zabbix_can_network on \
            && echo "SELinux : zabbix_can_network active."
    else
        warn "Booleen SELinux zabbix_can_network absent, etape ignoree."
    fi
fi

# --- 5. Service ---------------------------------------------------------------------
echo "5/6 : Activation et redemarrage du service zabbix-proxy..."
$SUDO systemctl enable zabbix-proxy || die "Impossible d'activer zabbix-proxy."
# restart (et non enable --now) : un service deja demarre doit relire la configuration.
$SUDO systemctl restart zabbix-proxy || die "Impossible de demarrer zabbix-proxy."
sleep 3
if ! $SUDO systemctl is-active --quiet zabbix-proxy; then
    $SUDO journalctl -u zabbix-proxy -n 20 --no-pager >&2
    die "zabbix-proxy n'est pas actif apres le demarrage."
fi
echo "zabbix-proxy est actif."
echo "Pare-feu : en mode actif, aucune ouverture entrante n'est necessaire."

# --- 6. Verifications ----------------------------------------------------------------
echo "6/6 : Verifications..."
echo "Parametres appliques :"
$SUDO grep -E '^(ProxyMode|Server|Hostname|DBName)=' "$CONFIG_FILE"

if timeout 5 bash -c "exec 3<>/dev/tcp/${SERVER_HOST}/${SERVER_PORT}" 2> /dev/null; then
    echo "Connexion sortante vers ${SERVER_HOST}:${SERVER_PORT} : OK."
else
    warn "Connexion vers ${SERVER_HOST}:${SERVER_PORT} impossible (pare-feu, DNS ou serveur arrete ?)."
fi

check_clock "$SERVER_HOST"

echo "Dernieres lignes du journal :"
$SUDO tail -n 8 "$LOG_FILE" 2> /dev/null

# Test SNMP facultatif d'un lecteur
READER_IP="${READER_IP:-}"
if [ -z "$READER_IP" ] && [ -t 0 ]; then
    read -r -p "IP d'un lecteur a tester en SNMP v2c (Entree pour passer) : " READER_IP
fi
if [ -n "$READER_IP" ] && ! command -v snmpget > /dev/null 2>&1; then
    warn "snmpget absent (net-snmp-utils non installe) : test SNMP ignore."
    READER_IP=""
fi
if [ -n "$READER_IP" ]; then
    COMMUNITY="${SNMP_COMMUNITY:-}"
    if [ -z "$COMMUNITY" ] && [ -t 0 ]; then
        read -r -p "Community SNMP [public] : " COMMUNITY
    fi
    COMMUNITY="${COMMUNITY:-public}"
    echo "Test SNMP de ${READER_IP} (sysName, sysDescr, sysObjectID) :"
    if SNMP_OUT=$(snmpget -v2c -On -c "$COMMUNITY" -t 2 -r 1 "$READER_IP" \
                  1.3.6.1.2.1.1.5.0 1.3.6.1.2.1.1.1.0 1.3.6.1.2.1.1.2.0 2>&1); then
        echo "$SNMP_OUT"
        describe_snmp "$SNMP_OUT"
    else
        echo "$SNMP_OUT" >&2
        case "$SNMP_OUT" in
            *authorizationError*)
                warn "${READER_IP} repond mais refuse la lecture (authorizationError) : parfois passager sur les Speedway, relancer le test, puis verifier la community." ;;
            *)
                warn "Pas de reponse SNMP de ${READER_IP} (community, SNMP desactive ou UDP 161 filtre)." ;;
        esac
    fi
fi

# <client> ou <client>-<site>, repris dans les noms a creer dans l'interface.
SCOPE="${PROXY_NAME#client-}"; SCOPE="${SCOPE%-proxy-*}"

echo "--- Installation terminee ---"
echo "Etapes suivantes, dans l'interface Zabbix (details dans le manuel) :"
echo "1. Administration > Proxies > Creer un proxy"
echo "     Nom  : ${PROXY_NAME}   (identique, casse comprise)"
echo "     Mode : Actif"
echo "2. Regle de decouverte 'Lecteurs RFID - ${SCOPE}', par ce proxy, avec DEUX controles SNMPv2 :"
echo "     1.3.6.1.2.1.1.5.0 (sysName) et 1.3.6.1.2.1.1.1.0 (sysDescr)"
echo "3. Action de decouverte 'Enrolement lecteurs RFID - ${SCOPE}'"
echo "     Conditions (toutes) : regle = 'Lecteurs RFID - ${SCOPE}' ET valeur recue contient 'Speedway'"
echo "     Groupe : Lecteurs/RFID/${SCOPE/-//}"
echo "     Modele : ${READER_TEMPLATE}   (seul : il contient deja ICMP Ping)"
echo "4. Renommer chaque lecteur en client-${SCOPE}-rfid-<NN>, tag repere=<nom d'usine>"

exit 0
