#!/bin/bash

ACCOUNTS="$HOME/.config/sophos/accounts"
COOKIE="$HOME/.config/sophos/cookies"
STATE="$HOME/.config/sophos/state"

# Portal host. Override order: $SOPHOS_HOST env var, then
# ~/.config/sophos/host (one line), else the built-in default.
HOST_FILE="$HOME/.config/sophos/host"
if [[ -n "$SOPHOS_HOST" ]]; then
    HOST="$SOPHOS_HOST"
elif [[ -f "$HOST_FILE" ]]; then
    HOST="$(sed '/^[[:space:]]*#/d;/^[[:space:]]*$/d' "$HOST_FILE" | head -n1)"
fi
HOST="${HOST:-http://172.16.73.12:8090}"

KEEPALIVE=170

# Millisecond timestamp. BSD date (macOS) has no %N, so fall back to seconds*1000.
now_ms() {
    local MS
    MS=$(date +%s%3N 2>/dev/null)
    if [[ "$MS" =~ ^[0-9]+$ ]]; then
        echo "$MS"
    else
        echo "$(date +%s)000"
    fi
}
RETRY_DELAY=30

# Backoff bounds for when the portal host itself is unreachable (not yet on
# the network, gateway down). We retry fast at first, then back off up to a cap.
NET_RETRY_MIN=3
NET_RETRY_MAX=30

# How many times to retry a single account on a transient (network) error
# before moving on to the next one.
LOGIN_ATTEMPTS=3

# A SIGUSR1 (sent by `sophos retry`) forces the client to drop the current
# account immediately and search again, instead of waiting for the next
# keepalive to fail.
FORCE_RETRY=false
trap 'FORCE_RETRY=true' SIGUSR1

mkdir -p "$HOME/.config/sophos"
chmod 700 "$HOME/.config/sophos"

if [[ ! -f "$ACCOUNTS" ]]; then
    echo "Accounts file not found: $ACCOUNTS"
    exit 1
fi

# Portable read loop (macOS ships bash 3.2, which has no mapfile).
ACCOUNT_LIST=()
while IFS= read -r LINE || [[ -n "$LINE" ]]; do
    ACCOUNT_LIST+=("$LINE")
done < <(sed '/^[[:space:]]*#/d;/^[[:space:]]*$/d' "$ACCOUNTS")

COUNT=${#ACCOUNT_LIST[@]}

if (( COUNT == 0 )); then
    echo "No accounts configured."
    exit 1
fi


# Can we reach the portal host at all? Returns 0 if a TCP/HTTP connection
# succeeds (any HTTP reply), 1 if the host is unreachable.
portal_reachable() {
    curl -sS -o /dev/null \
        --connect-timeout 3 \
        --max-time 8 \
        "$HOST/" >/dev/null 2>&1
}

# Block until the portal host is reachable, backing off between tries so a
# disconnected machine keeps looping cheaply instead of churning accounts.
wait_for_portal() {
    local DELAY="$NET_RETRY_MIN"
    while ! portal_reachable; do
        echo "[$(date '+%H:%M:%S')] portal $HOST unreachable — retry in ${DELAY}s"
        sleep "$DELAY"
        DELAY=$(( DELAY * 2 ))
        (( DELAY > NET_RETRY_MAX )) && DELAY="$NET_RETRY_MAX"
        [[ "$FORCE_RETRY" == true ]] && { FORCE_RETRY=false; break; }
    done
}

# Returns: 0 = logged in, 1 = bad credentials, 2 = network/transient error.
login() {
    local USER="$1"
    local PASS="$2"
    local RC

    rm -f "$COOKIE"

    RESPONSE=$(curl -sS \
        --connect-timeout 5 \
        --max-time 15 \
        -c "$COOKIE" \
        -b "$COOKIE" \
        -H "Content-Type: application/x-www-form-urlencoded" \
        --data-urlencode "mode=191" \
        --data-urlencode "username=$USER" \
        --data-urlencode "password=$PASS" \
        --data-urlencode "a=$(now_ms)" \
        --data-urlencode "producttype=0" \
        "$HOST/login.xml")
    RC=$?

    if (( RC != 0 )); then
        return 2
    fi

    if echo "$RESPONSE" | grep -q \
        '<status><!\[CDATA\[LIVE\]\]></status>'; then
        return 0
    fi

    return 1
}


keepalive() {
    local USER="$1"

    RESPONSE=$(curl -sS \
        --connect-timeout 5 \
        --max-time 15 \
        -b "$COOKIE" \
        -G \
        --data-urlencode "mode=192" \
        --data-urlencode "username=$(printf '%s' "$USER" | tr '[:upper:]' '[:lower:]')" \
        --data-urlencode "a=$(now_ms)" \
        --data-urlencode "producttype=0" \
        "$HOST/live")

    echo "$RESPONSE" | grep -qi "ack"
}


while true; do

    FOUND_ACCOUNT=false

    # Don't churn through accounts while the host is unreachable; wait until
    # the portal answers, then search.
    wait_for_portal

    echo "Searching for a working Sophos account..."

    # Start from a random account so we don't always
    # hammer the first account in the file.
    START=$(( RANDOM % COUNT ))

    for ((OFFSET=0; OFFSET<COUNT; OFFSET++)); do

        INDEX=$(( (START + OFFSET) % COUNT ))

        ACCOUNT="${ACCOUNT_LIST[$INDEX]}"

        USER="${ACCOUNT%%:*}"
        PASS="${ACCOUNT#*:}"

        echo "Trying account: $USER"

        # Retry this account on transient network errors before giving up.
        LOGIN_RC=1
        for ((ATTEMPT=1; ATTEMPT<=LOGIN_ATTEMPTS; ATTEMPT++)); do
            login "$USER" "$PASS"
            LOGIN_RC=$?
            (( LOGIN_RC != 2 )) && break
            echo "  ↻ $USER — network error (attempt $ATTEMPT/$LOGIN_ATTEMPTS)"
            sleep "$NET_RETRY_MIN"
        done

        if (( LOGIN_RC == 0 )); then

            echo "✓ Working account found: $USER"
            echo "✓ Sophos session active"

            printf '%s\t%s\n' "$USER" "$(date '+%Y-%m-%d %H:%M:%S')" > "$STATE"

            FOUND_ACCOUNT=true

            # Keep this account alive until the session dies.
            while true; do

                # Sleep in the background and wait on it, so a SIGUSR1
                # interrupts the wait immediately for a forced retry.
                sleep "$KEEPALIVE" &
                SLEEP_PID=$!
                wait "$SLEEP_PID" 2>/dev/null

                if [[ "$FORCE_RETRY" == true ]]; then
                    FORCE_RETRY=false
                    kill "$SLEEP_PID" 2>/dev/null
                    echo "[$(date '+%H:%M:%S')] ⟳ $USER — forced retry requested"
                    echo "Searching for another working account..."
                    break
                fi

                if keepalive "$USER"; then
                    echo "[$(date '+%H:%M:%S')] ✓ $USER — session alive"
                else
                    echo "[$(date '+%H:%M:%S')] ✗ $USER — session lost"
                    echo "Searching for another working account..."
                    break
                fi

            done

            break
        else
            echo "✗ $USER failed"
        fi

    done

    if [[ "$FOUND_ACCOUNT" == false ]]; then
        echo
        echo "No working accounts found."
        echo "Retrying in ${RETRY_DELAY}s..."
        sleep "$RETRY_DELAY"
    fi

done
